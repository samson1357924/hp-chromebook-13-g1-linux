<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🚀 快速上手指南 (Quick Start Guide)

本指南將在幾分鐘內引導您在 **HP Chromebook 13 G1**（Google `chell`，baseboard `lars` family，Skylake-Y）上啟用 Linux。

> **第一個常見陷阱**：Ubuntu 安裝程式只會透過 **Ubuntu (safe graphics)**，
> 或在 GRUB 按 `e` 並在 `linux` 行尾加上 `nomodeset`，進入 live／安裝介面。
> 詳見 [PITFALL-01: nomodeset for installer](pitfalls/01-safe-graphics-nomodeset.md)。

## ⚡ 一鍵全自動安裝 (One-Liner Setup)

複製並執行以下指令，全自動安裝鍵盤頂排映射、ALSA UCM2 音效設定（AVS）、電源與 EC 調校及圖形修正：

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git ~/projects/hp-chromebook-13-g1-linux
cd ~/projects/hp-chromebook-13-g1-linux
bash setup.sh --all
```

## 🧭 常用指令一覽

| 目的 | 指令 |
| :--- | :--- |
| **一鍵全功能安裝（鍵盤＋音訊＋電源＋EC＋圖形修正）** | `bash setup.sh --all` |
| **音訊安裝／修復（AVS SSM4567/NAU8825）** | `bash setup.sh --audio` 或 `bash ./audio/install-audio.sh --install` |
| **僅音訊診斷** | `bash ./audio/install-audio.sh --check` |
| **僅安裝鍵盤頂排映射** | `bash setup.sh --keyboard` 或 `bash ./keyboard/install-keyboard.sh` |
| **僅安裝電源管理調校** | `bash setup.sh --power` |
| **僅安裝 EC 工具** | `bash setup.sh --ec` |
| **啟用電池保護服務（預設 90%；範例 85%；若服務已在執行，安裝程式會自動重啟）** | `./ec/install-ec.sh --enable-battery-limit 85` |
| **圖形修正（移除 nomodeset；腳本僅處理 Debian/Arch GRUB 與 Debian initramfs——其他發行版見下方第 1 步與疑難排解第 9 節）** | `bash setup.sh --graphics` 或 `bash ./scripts/fix-graphics.sh` |
| **系統硬體綜合診斷** | `bash setup.sh --check` 或 `bash ./scripts/detect-hardware.sh` |
| **診斷封包** | `bash setup.sh --sysreport` |
| **預覽所有變更 (Dry-Run)** | `bash setup.sh --all --dry-run` |
| **未驗證硬體（閘門 #42）** | 具系統變更的安裝僅接受精確層級的 Chell DMI（`product_name` 為 Chell（任何廠商）；或 HP 家族廠商＋`chromebook 13 g1` product 序列（包含完整字串 `HP Chromebook 13 G1`；HP 家族包含 HP Inc 等前綴變體）；或 product 為空／泛用值時以 board Chell 判斷），否則拒絕；`--check`／`--uninstall` 仍可使用。如需刻意覆寫，請使用 `bash setup.sh --all --allow-unverified` 或 `CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 bash setup.sh --all`。在精確層級之外，只安裝鍵盤時僅當 `sys_vendor`＋`product_name` 符合已出貨 hwdb 規則（Google 的 Chell／Glados／Lars／Dratini／Hatch；HP／Hewlett-Packard 的 Chell、`HP Chromebook 13 G1`、c640）才不需 opt-in——僅憑 board／family 判斷為 Lars／Glados 並不符合資格；原始 `sys_vendor`／`product_name` 的大小寫與連字號也必須符合已出貨 hwdb 規則（例如 `Lars` 而非 `lars`、`Hewlett-Packard` 須含連字號），其他拼法需 `--allow-unverified`。`CROS_DMI_DIR` 測試替身視為模擬來源，同樣需要 opt-in 才能執行真實安裝；dry-run 預覽則可免。 |
| **一鍵解除安裝與還原** | `bash setup.sh --uninstall` |

## 📝 安裝後事項

僅 Fedora：在任何手動 `grubby` 變更前先儲存一次變更前基線（受保護的寫入不會覆寫非空的既有基線；若區塊回報基線未儲存，請停止且不要變更核心參數）：

```bash
if sudo install -d -m 700 /var/backups/chell &&
   sudo sh -c '[ -s /var/backups/chell/grubby-before.txt ] ||
     { grubby --info=ALL > /var/backups/chell/grubby-before.txt.tmp &&
       [ -s /var/backups/chell/grubby-before.txt.tmp ] &&
       mv /var/backups/chell/grubby-before.txt.tmp /var/backups/chell/grubby-before.txt; }'; then
  echo "Baseline is saved (or already exists) - safe to edit kernel arguments."
else
  echo "Baseline was not saved - aborting without changing kernel arguments." >&2
  false
fi
```

之後安裝的 kernel 不在此基線中：[疑難排解與常見陷阱 FAQ](TROUBLESHOOTING.md) 第 9 節（a）的修復區塊會在首次編輯這類 kernel 前，於 `/var/backups/chell/grubby-before.d/` 儲存各 kernel 的記錄，且絕不覆寫。

1. **圖形**：若經由安全圖形模式安裝，請先執行 `bash ./scripts/fix-graphics.sh` 以啟用 `i915` 加速。腳本範圍：在 `nomodeset` 分支中，它會先寫入共用 modprobe conf（modprobe／依賴失敗會在編輯 GRUB 前中止），再嘗試 Debian/Arch GRUB 重新產生與 Debian initramfs 更新，兩者皆容忍失敗（`|| true`），而 `power/install-power.sh` 寫入相同 modprobe conf 但不做重建——因此請在所有檔案就位後，於每個發行版上手動完成：Fedora——先以上方區塊儲存變更前基線（非空的基線絕不覆寫），再執行 [疑難排解與常見陷阱 FAQ](TROUBLESHOOTING.md) 第 9 節（a）的受保護 Fedora 區塊以移除 `nomodeset`：它會先儲存並驗證各 kernel 的記錄、僅修正一個明確條目、驗證該條目並重建 initramfs（僅修正一個明確條目：kernel 更新後請重新套用；只有在您自己有 `/etc/kernel/cmdline` 與 `GRUB_CMDLINE_LINUX` 的記錄時才使用 `--update-kernel=ALL`）；Debian/Ubuntu、Arch 與 openSUSE——先備份再以 `&&` 串接編輯與重新產生，例如 Debian/Ubuntu：`backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)"; [ ! -e "$backup" ] && sudo cp -a /etc/default/grub "$backup" && sudo sed -i 's/ *nomodeset//g' /etc/default/grub && sudo update-grub && sudo update-initramfs -u`（Arch/openSUSE：同樣先 `cp -a` 備份並執行 `sed`，再分別執行 `sudo grub-mkconfig -o /boot/grub/grub.cfg`／`sudo grub2-mkconfig -o /boot/grub2/grub.cfg`）；NixOS——在 `configuration.nix` 設定 `boot.kernelParams`；systemd-boot——編輯條目的 `options` 行。完整指令字面值與完整順序規則見 [疑難排解與常見陷阱 FAQ](TROUBLESHOOTING.md) 第 9 節標準程序。接著在所有檔案就位**後**執行**一次**最終 initramfs 重建（依發行版適用者：`sudo update-initramfs -u`／`sudo dracut --regenerate-all --force`／`sudo mkinitcpio -P`／`sudo nixos-rebuild switch`），驗證實際啟動條目已無 `nomodeset`，並**僅在**重新產生與重建都成功時才重新開機。重新開機後請驗證 `cat /proc/cmdline`（無 `nomodeset`）、`lsmod | grep i915`，以及 `cat /sys/module/i915/parameters/enable_psr /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc`（隨附 modprobe conf 生效時，預期為 `0 0 0`）。
2. **音效**：請使用 `aplay -l`／`arecord -l` 實際列出的裝置。編號由安裝器依序
   偵測：即時（live）的 `obsolete_card_names` 參數
   （`/sys/module/snd_soc_avs/parameters/obsolete_card_names`）、明確的
   cmdline／`modprobe` 設定（cmdline 優先於 `modprobe.d`）、再來才是
   kernel >= 6.16 fallback——不是只看 kernel 版本。在新編號下，
   `aplay -l` 應顯示 `AVS I2S SSM4567`／`AVS I2S NAU8825`（PCM device `0`）／
   `AVS HDMI`（devices `0-2`），`arecord -l` 應顯示 `AVS DMIC`
   （PCM device `0`）；快速試聽（新編號範例）：
   `speaker-test -D plughw:SSM4567,0 -c2 -l1`。舊編號下（例如
   kernel < 6.16 fallback 或 `obsolete_card_names=1`），請使用
   `aplay -l` 顯示的裝置（SSM4567 通常為 device `1`，例如
   `plughw:SSM4567,1`）。兩種情形下 `wpctl status` 都應列出
   `* Built-in Speakers (SSM4567)` 與 `Internal Digital Mic (DMIC)`；只有
   `Dummy Output` 時，**可能**表示 UCM PCM 修補缺失或不符——請先執行
   `bash ./audio/install-audio.sh --check` 並參閱疑難排解第 4 節，再執行
   `--install`。
3. **EC 與電池**：執行 `bash setup.sh --all`（或 `bash setup.sh --ec`）後，EC 工具會安裝為
   `c640-ec-control`。`c640-ec-control status` 一律透過 sysfs 顯示電池；風扇與溫度
   僅在 ectool 存在時顯示（EC 安裝程式不會提供 ectool，除非您已將 ectool 放在
   `ec/bin/ectool`）。`c640-ec-control battery-limit 85` 僅一次性評估：它檢查當下
   的 AC 狀態與電量，僅在接上 AC 且 capacity>=85% 時抑制充電（否則為
   auto/normal，包括未接電源時）；它不會監控後續變化，不會寫入
   `/etc/default/c640-battery-limit`，且執行中守護程式會覆寫它
   （每 30 秒重新評估）。若要跨重新開機／喚醒的持久保護，請改為啟用服務：
   `./ec/install-ec.sh --enable-battery-limit 85`（不帶參數預設 90；有效範圍
   20-95）。若服務已在執行，安裝程式本身會重啟該服務，並驗證新的 invocation
   與已發布的上限；僅在手動編輯 `/etc/default/c640-battery-limit` 後，或安裝
   程式回報失敗時，才需手動執行 `sudo systemctl restart c640-battery-limit.service`
   作為後備。請以
   `journalctl -u c640-battery-limit -n 20` 與
   `cat /sys/class/power_supply/BAT0/charge_behaviour`（達上限且接上 AC 時應為
   `[inhibit-charge]`，否則為 auto/normal）驗證新上限。輪詢僅在清醒時執行（每 30 秒一次，喚醒時另執行一次），因此在 AC 且低於上限時進入睡眠，可能讓 auto/normal 充電在睡眠期間持續超過上限，直到喚醒鉤子抑制充電為止。執行採盡力而為，經由 sysfs `charge_behaviour` 及／或 ectool；若 `charge_behaviour` 缺失，或在 AC 且達上限時未顯示 `[inhibit-charge]`，請勿假定已強制執行（詳見疑難排解第 8 節）。選用且具暫時性，
   僅限輕負載：`c640-ec-control fan-silent` 經由 ectool 將風扇 duty 設為 0
   （需要 ectool；腳本不會監控溫度，也沒有時間限制）；之後以
   `c640-ec-control fan-auto` 恢復，或若溫度上升，請使用 `c640-ec-control fan-auto`。
4. **鍵盤**：預設 `systemd-hwdb` 會將頂排映射為 ChromeOS/多媒體動作鍵（Back、Forward、Refresh、Fullscreen/F11、Overview/Scale、亮度、靜音、音量），本身不產生 F1-F10。需要 F1-F10 時，先執行 `bash setup.sh --keyboard`（keyd 設定綁定 hwdb 鍵名），再依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) 的正式流程操作（中文版：[keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)）：唯讀檢查、決策關卡（全新安裝時，`chell.conf` 已存在表示停止——不要覆寫它；既有的唯一擁有者設定只能經由暫存副本「更新既有安裝」小節更新；只有萬用字元的 `default.conf` 不衝突）、唯一快照、啟用前驗證、現行 invocation 驗證與完整還原。流程會將選用設定安裝為 `/etc/keyd/chell.conf`，不會取代 `/etc/keyd/default.conf`；遷移時會先備份該檔案，只編輯 `[ids]` 中 Chell 的擁有權，其他 id 與綁定皆保持不變。按住 Search 時會立即作為 Meta/Super（`overload(meta, capslock)` + `overload_tap_timeout=200`：輕觸 → CapsLock、按住 → Meta 層 `[meta:M]`）；短於 200 ms 且期間未按其他鍵的輕觸也會送出 CapsLock。Search+頂排鍵無論放開順序都會送出 F1-F10；單按頂排鍵仍保留其多媒體/動作鍵。在同一 `[meta:M]` 層中，按住 Search/Meta + Backspace → `Delete`（單按 Backspace 仍為 Backspace）；左側 Alt+Backspace → `Delete` 是選用、預設註解未啟用的綁定；需取消兩行（`# [alt:A]` 與 `# backspace = delete`）的註解才會啟用 — 全新正式安裝時在 repo `cros.conf` 中取消註解，既有安裝時則在暫存的擁有者設定中取消註解（若該已安裝檔案早於註解區塊，依「更新既有安裝」小節新增／合併 `[alt:A]` 區塊；絕不直接編輯 `/etc/keyd/` 下的生效中檔案，也絕不將 repo `cros.conf` 複製覆寫既有或已客製化的設定）。它可與 Search 綁定共存（終端機刪除前一個字的取捨見 [keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)）。`k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分；USB/藍牙外接鍵盤會保有自己的設定（任何宣稱 `0001:0001` 的其他 AT 鍵盤，例如 PS/2 或 uinput，也會符合）。

## 📖 下一步閱讀

* 遇到任何疑難雜症？請參閱 [疑難排解與常見陷阱 FAQ (TROUBLESHOOTING.md)](TROUBLESHOOTING.md)。
* 想了解 MrChromebox 刷機與硬體寫入保護解除？請參閱 [韌體刷機與還原指南 (FIRMWARE.md)](FIRMWARE.md)。
* 特定發行版專屬指南？請參閱 [Ubuntu/Debian](distros/ubuntu-debian.md)、
  [Fedora](distros/fedora.md)、[Arch](distros/arch-linux.md)、
  [NixOS](distros/nixos.md)、[openSUSE](distros/opensuse.md)。
