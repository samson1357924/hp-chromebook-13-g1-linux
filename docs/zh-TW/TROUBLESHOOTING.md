<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🛠️ 疑難排解與避坑 FAQ (Troubleshooting & Pitfall Guide)

> **首次安裝**：若 USB 安裝程式顯示黑畫面，請見 [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md)
> ——必須選擇 **Ubuntu (safe graphics)**，或透過 GRUB `e` 加入 `nomodeset`。

本文整理了在 **HP Chromebook 13 G1 (Google `chell`)** 安裝與使用 Linux 時
最常遇到的問題與根本解決之道。

---

## 🖥️ 顯示與螢幕問題 (Graphics & Display)

### 1. 安裝時選「Try or Install Ubuntu」黑畫面卡在 logo
* **根本原因**：`i915` KMS 驅動與 chell 韌體 GOP/VBT 時序相衝。
* **解決方法**：GRUB 選單選擇 **`Ubuntu (safe graphics)`** 或在開機參數手動加入 `nomodeset`。詳見 [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md)。

### 2. 安裝後仍使用 simpledrm，無 i915 硬體加速 (`lsmod` 無 i915)
* **根本原因**：安裝程式將 `nomodeset` 殘留在 `/etc/default/grub`。
* **解決方法**：執行 `./scripts/fix-graphics.sh` 或手動移除 `nomodeset` 後更新 GRUB 並重開機。

### 3. `xrandr` 只顯示 `None-1`／`simpledrm`／無背光
* **解決方法**：與第 2 節相同——啟用 `i915` 後，`ls /sys/class/backlight/` 應出現背光裝置。

### 3.1 開機時 i915 驅動已載入，但面板全黑屏（CDCLK 337.5MHz FIFO Underrun 陷阱）
* **症狀**：螢幕背光已亮，`lsmod | grep i915` 正常，SSH、GDM3 登入器與 GNOME Wayland 背景皆正常，但實體面板全黑無畫面。核心日誌出現 `[drm] *ERROR* CPU pipe A FIFO underrun`。
* **根本原因**：MrChromebox UEFI GOP 韌體開機時將 CDCLK 設定於 337.5 MHz。Linux `i915` 驅動開機時採用 fastboot 無縫接管，未在初始階段觸發完整 Modeset 重算時鐘。由於 3200x1800@60Hz 螢幕像素時鐘需 361.31 MHz（> 337.5 MHz），導致開機瞬間顯示管線 FIFO 欠載當鎖。
* **解決方法**：
  ```bash
  # 線上即時復原（發送 DPMS 訊號觸發 Modeset 重算時鐘至 450 MHz）
  ./scripts/fix-graphics.sh --cycle-dpms

  # 一鍵持久化設定（安裝開機自動修復服務 + 配置 i915 參數）
  sudo ./scripts/fix-graphics.sh
  ```
* **深度剖析**：詳見 [docs/zh-TW/deep-dive/i915-graphics-cdclk.md](deep-dive/i915-graphics-cdclk.md)。

---

## 🔊 音效問題 (Audio)

### 4. 系統音效無聲 — 只剩 `Dummy Output`（kernel >= 6.16 的 UCM PCM 索引錯配）

* **檢查**：`wpctl status` 的 Sinks 只剩 `Dummy Output`（沒有 `* Built-in Speakers (SSM4567)`）；`pw-dump` 顯示每張 AVS 卡只有 `{off, pro-audio}`、作用中 profile 為 `off`；`aplay -D hw:SSM4567,1 ...` 以 ENOENT 失敗（此 ENOENT 在修復前後都會出現，因為 kernel >= 6.16 只暴露 device `0`，所以不能作為判別；請改看 `wpctl status` 與 UCM 的 `grep hw:\\${CardId},`）。kernel >= 6.16 起 SSM4567/NAU8825/DMIC 只暴露 PCM device `0`；HDMI 卡（`avs_hdaudio`）仍保有 device `0`-`2`（HDMI1-HDMI3）。
* **根本原因**：kernel >= 6.16 重新命名 AVS 卡（`AVS I2S SSM4567`、`AVS I2S NAU8825`、`AVS DMIC`、`AVS HDMI`）並重編 FE PCM 編號；發行版 UCM 仍引用 `hw:${CardId},1`（SSM4567/NAU8825）與 `,2`（DMIC），PipeWire 的 ACP 後端開不了 PCM、建不出 HiFi profile，所有卡停留在 profile `off`，沒有硬體 sink，PipeWire 只能退回靜音的 `Dummy Output`——應用程式「播放成功」卻無聲（exit 0）。完整鏈路見 [audio/docs/root-cause.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/root-cause.md)。
  * `alsaucm -c hw:SSM4567 dump text` 可能 exit 0 並顯示 `Verb.HiFi`，但 profile 仍建構失敗——解析成功**不代表** PCM 開得起來。
  * 次要：HDMI 與喇叭的優先權平手，由 `50-avs-chell.conf` 修正（喇叭 1500 > HDMI 500；主要在有帶音訊的螢幕時才影響）。
* **解決方法**：執行本專案一鍵安裝指令：

  ```bash
  sudo ./audio/install-audio.sh --install   # conf.d symlink + ,1/,2 -> ,0 + mixer + WirePlumber
  ./audio/diagnose-audio.sh
  wpctl status                              # 應見 Built-in Speakers (SSM4567) + Internal Digital Mic (DMIC)
  speaker-test -D plughw:SSM4567,0 -c2 -l1
  ```

  > **`alsa-ucm-conf` 套件更新後請重跑安裝器**：更新會覆寫已修補的 UCM HiFi 檔，`,1`／`,2` 舊索引會回來。
  Chell 使用 Intel AVS（`snd_soc_avs`），不需要 SOF UCM（與 c640 的 `sof-rt5682` 不同）。

### 4.1 登入後喇叭音量極低或無聲

* **根本原因**：登入時 WirePlumber 會還原它儲存的節點音量（實測低至 `0.06`）並寫回 `DSP Volume`，覆蓋安裝器設定；重裝/重啟後 `Left/Right Master` 也會重置到 `15/255 (-65dB)`、`DSP Volume` 回到 `0`，等效靜音但開關顯示 `[on]`。
* **檢查**：`wpctl get-volume @DEFAULT_AUDIO_SINK@`（diagnose 腳本在低於 `0.2` 時警告）。
* **解決方法**：持久旋鈕是 `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5`；若 mixer 本身被重置，再重跑 `sudo ./audio/install-audio.sh --install`（會設 `Left/Right Master 191`、`DSP 1500000000` 並 `alsactl store`）。

### 4.2 內建麥克風 (DMIC) 無聲或裝置消失

* **根本原因**：與上方相同的 UCM PCM 索引問題——DMIC 擷取引用 `hw:${CardId},2`，但 kernel >= 6.16 只暴露 device `0`；安裝器也會把 `,2` 改寫為 `,0`。
* **檢查／解決方法**：

  ```bash
  sudo ./audio/install-audio.sh --install      # 同時修 DMIC CapturePCM 索引
  wpctl status                                 # Sources: Internal Digital Mic (DMIC)
  arecord -D plughw:DMIC,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav
  aplay -D plughw:SSM4567,0 /tmp/mic.wav       # 或用其他裝置檢視 WAV
  ```

  `dmesg` 的 DMIC NHLT 警告 `Endpoint format configuration not found` 無害。

### 5. 耳機麥克風無聲

* **解決方法**：`arecord -l` 檢查 `NAU8825` 擷取裝置；用 `wpctl status` 查看 Sources。

### 5.1 耳機插入後喇叭仍出聲，或無法自動切換

* **解決方法**：重新啟動當前使用者的 WirePlumber 服務：

  ```bash
  systemctl --user restart wireplumber
  ```

### 5.2 從休眠 (Sleep/Resume) 喚醒後音效啞音

* **解決方法**：

  ```bash
  systemctl --user restart wireplumber pipewire
  ```

---

## ⌨️ 鍵盤與輸入問題 (Keyboard)

### 6. 頂排功能鍵（上一頁/重新整理/亮度/音量）按了無反應

* **根本原因**：系統缺少 `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` 掃描碼映射。
  預設映射提供 Back、Forward、Refresh、Fullscreen/F11、Overview/Scale、亮度、靜音與音量鍵，本身不產生 F1-F10。
* **解決方法**：

  ```bash
  ./setup.sh --keyboard
  ```

### 6.1 想要 F1-F10、用 Search+Backspace 產生 Delete，或將 Search 鍵設定為「短按 CapsLock、長按 Super/Meta」

* **解決方法**：先安裝並套用 hwdb 頂排映射（`./setup.sh --keyboard`），因為 keyd 設定綁定 hwdb 鍵名。再依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) 的正式流程操作（中文版：`keyboard/README.zh-TW.md`）：唯讀檢查、決策關卡（全新安裝時，`chell.conf` 已存在表示停止——不要覆寫它；既有的唯一擁有者設定只能經由「更新既有安裝」小節更新；只有萬用字元的 `default.conf` 不衝突）、唯一快照、啟用前驗證、現行 invocation 驗證與完整還原。流程會將選用設定安裝為 `/etc/keyd/chell.conf`，不會取代 `/etc/keyd/default.conf`；遷移時會先備份該檔案，只移除 Chell 的 id 行。
* **行為**：按住 Search 時會立即作為 Meta/Super（`overload(meta, capslock)` + `[global] overload_tap_timeout=200`：輕觸 → CapsLock、按住 → Meta 層）；短於 200 ms 且按住 Search 期間未按其他鍵的輕觸才送出 CapsLock（≥200 ms 或期間按過其他鍵則不會）。Search+頂排無論放開順序都會產生 F1-F10；單按頂排鍵則保留其多媒體/動作鍵。在同一 `[meta:M]` 層中，按住 Search/Meta + Backspace → `Delete`（此綁定在 `cros.conf` 中預設啟用）；單按 Backspace 仍為 Backspace。
* **選用的左側 Alt+Backspace → `Delete`（預設未啟用）**：絕不直接編輯 `/etc/keyd/` 下的生效中檔案，也絕不將 repo 的 `cros.conf` 複製覆寫至既有或已客製化的設定。請只依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md)（中文版：`keyboard/README.zh-TW.md`）的自包含「更新既有安裝」小節操作：它只暫存並驗證單一擁有者設定，只啟用該檔案；配對存在時取消兩行註解，配對缺失時依小節所述新增或合併 `[alt:A]` 區塊（本機 `backspace` 綁定衝突時停止）；它保留已記錄的服務狀態（已停止或 disabled 的服務不會僅因更新而被 enable 或啟動，即時驗證延至下次啟動時依當時的服務狀態判斷：active 則驗證、仍 inactive 則延後、`failed`／未知或原 active 現已停止則失敗並還原）、驗證新的現行 invocation 仍匹配同一擁有者，並在出錯時只還原該擁有者。不要以安裝或遷移的啟用／還原步驟替代它；還原經由同一小節進行。它可與 Search 綁定共存，右側 Alt／AltGr（`rightalt`／`altgr`）維持不變。取捨：左側 Alt+Backspace 在終端機中通常是刪除前一個字，因此啟用後會在內建鍵盤上全系統取代該行為。
* `k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分。USB/藍牙外接鍵盤有不同 id，會保有自己的設定；任何宣稱 `0001:0001` 的其他 AT 鍵盤（例如 PS/2、uinput）也會符合。
* **裝置探索／日誌證據**：若不清楚內建鍵盤的 device id，先停止 `keyd`（`sudo systemctl stop keyd`），執行 `sudo keyd.rvaiya monitor`（Debian/Ubuntu 套件）或 `sudo keyd monitor`（原始碼編譯），按下 Search 與任一頂排鍵，記下**完整**的 device id，再執行 `sudo systemctl start keyd`。若要查看目前服務 invocation 的日誌，請使用 `journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"`。
* `keyd check` 需 keyd >= 2.6。`keyd.rvaiya` 是 Debian/Ubuntu 的**套件**執行檔（服務仍名為 `keyd`）；原始碼編譯會安裝 `keyd` 於 `/usr/local/bin/keyd`，因此該處適用 `keyd check ...`。Ubuntu 26.04 內建 2.5.0，指令會印出用法並以 0 結束，但**不會驗證任何內容** — 正式流程的備援步驟已涵蓋此情況。
* X11 使用者在重啟 `keyd` 後可能需重新套用 `setxkbmap`。若設定錯誤導致無法打字，keyd 的緊急序列（同時按住 `Backspace` + `Escape` + `Enter`）**只是緊急停止**：不會還原檔案，且服務仍啟用時，下次啟動／開機仍會載入壞設定。請先保留 root shell 或第二個 TTY。

---

## 🔋 EC／電源

### 7. `/dev/cros_ec` 缺失

* **檢查**：`ls -l /dev/cros_ec` 應為 `crw-------`（MrChromebox 2606.1 正常）。
* **解決方法**：確認使用 MrChromebox UEFI，而非原廠 ChromeOS 韌體。

### 8. 電池充過上限（本機 85%，預設 90%），或出現 `ERROR: Old EC doesn't support sustainer`

* **症狀**：下達 `ectool chargecontrol normal 80 90` 出現 `ERROR: Old EC doesn't support sustainer`，
  或是系統在重開機、休眠喚醒後充超過上限（本機 85%、預設 90%）。
* **根本原因**：
  1. HP Chromebook 13 G1 (Chell) 搭載 ChromeOS EC v1 韌體 (`chell_v1.9.425`)。EC v1 僅支援硬體狀態切換
     (`normal`, `idle`, `discharge`)，韌體內部不支援自動維持百分比區間的 Sustainer 演算法。
  2. 在休眠期間或剛開機時，缺乏喚醒鉤子與開機提早啟動會留下暫態空窗，導致短暫以預設 normal 模式充電。
* **解決方案**：
  1. 使用專案強化後的 `c640-battery-limit.service` 與 `c640-ec-sleep.sh`：

     ```bash
     ./ec/install-ec.sh --enable-battery-limit   # 預設 90%；想要 85% 請改為 --enable-battery-limit 85
     ```

  2. 該服務隨開機啟用（`multi-user.target`），以守護程式 (`battery-daemon`，
     上限讀自 `/etc/default/c640-battery-limit`) 運作，並由 `systemd-sleep`
     喚醒鉤子在喚醒時重新套用，主動下達 0 mA AC 旁路
     (`idle` / `inhibit-charge`)，無需依賴 EC Sustainer 即可精準控電。
  3. 執行 `c640-ec-control status` 或 `ectool battery` 驗證（到達上限時目前充電電流應為 `0 mA`）。

### 9. 蓋螢幕休眠一整夜耗電過多 (超過 5~8%)

* **根本原因**：Intel 7265 Wi-Fi 背景喚醒 (WoWLAN) 或 PCIe ASPM 節能未完全
  啟用，導致 SoC 無法進入低功耗 Package C10 (SLP_S0#) 狀態。
* **解決方法**：
  1. 停用 Wi-Fi 睡眠喚醒：

     ```bash
     sudo iw phy phy0 wowlan disable
     ```

  2. 在 `/etc/default/grub` 中的 `GRUB_CMDLINE_LINUX_DEFAULT` 加上 `pcie_aspm=force`，並執行 `sudo update-grub`。
  3. 確認省電守護程式已啟用：`./setup.sh --power` 已安裝並啟用 `tlp` 與
     `thermald`（可用 `./power/install-power.sh --check` 查看狀態）；或自行安裝
     `tlp` 或 `power-profiles-daemon` 管理省電狀態。

### 10. 蓋上螢幕筆電不會休眠

* **解決方法**：確認 `/etc/systemd/logind.conf.d/99-hp-chell-lid.conf`
  （由 `./power/install-power.sh` 安裝）或 `/etc/systemd/logind.conf` 中設定：

  ```ini
  [Login]
  HandleLidSwitch=suspend
  HandleLidSwitchExternalPower=suspend
  ```

* **⚠️ 修改 logind 設定後請「重新開機」，不要執行 `systemctl restart
  systemd-logind`**：
  在桌面 session 進行中重啟 `systemd-logind` 會**登出所有已登入使用者**
  （session leader 在 deserialization 時遺失，導致整個 GNOME session 崩潰、
  使用者 manager 被強制結束，甚至看起來像系統當機）。而且新設定本來就要
  下次登入/開機才生效，所以重新開機（或登出再登入）才是正確且唯一安全的
  套用方式。

  ```bash
  # 不要這樣做：
  sudo systemctl restart systemd-logind

  # 請這樣做——重新開機後蓋螢幕規則即生效：
  sudo systemctl reboot
  ```

  *（2026-08-18 實測：重啟 systemd-logind 在 HP Chromebook 13 G1 上引發完整登出風暴，
  外觀上如同系統當機。）*

### 11. 開蓋喚醒後螢幕全黑（需按鍵/點擊才亮）

* **症狀**：盒蓋休眠（睡眠模式 `[s2idle] deep`；s2idle 為預設、deep 可用）後打開，系統已喚醒（`PM: suspend exit`）
  但面板**全黑**，直到按鍵或點擊才亮。不是當機——輸入一到鎖定畫面即正常。
* **根因（2026-08-18 兩個候選機制）**：
  1. **GNOME 使用者層再次黑屏**（最可能，符合「按鍵即恢復」特徵）：
     `gsd-power` 在休眠時關閉面板；螢幕護盾的鎖定動畫在顯示器關閉期間停滯，
     resume 後動畫完成、電源外掛又把螢幕**關回去**（GNOME/mutter#4111，
     修補候選 gnome-shell!3742——尚未合併）。
  2. **Skylake 的 i915 PSR resume bug**（gitlab.freedesktop.org/drm/i915），
     或 kernel 7.0 的 eDP 背光回歸（drm/i915/kernel#16791、#16825）。
     可能性較低——那些 bug 不會因按鍵而恢復。
* **解決方法（本專案）**：`power/install-power.sh` 的 modprobe 調校
  `options i915 enable_psr=0 enable_fbc=0 enable_dc=0` 是 repo 針對
  休眠/喚醒黑屏的候選對策。2026-08-19 已安裝並重開機，但**未解決本機的
  黑屏問題**（仍須按鍵才亮——使用者已接受此行為；見
  [VERIFICATION.md](verification.md)）。如想試用請套用後重開機：

  ```bash
  ./power/install-power.sh   # 或手動：
   sudo install -D -m 0644 power/modprobe.d/99-hp-chell-power.conf \
      /etc/modprobe.d/99-hp-chell-power.conf
  sudo update-initramfs -u
  sudo systemctl reboot
  ```

  > [!NOTE]
  > kernel ≥ 7.0 時安裝器會自動移除已刪除的 `iwlwifi d0i3_disable`
  > 參數（見該檔註解標頭）。
* **若 `enable_psr=0` 後面板仍黑**：在 `/etc/environment` 試
  `MUTTER_DEBUG_FORCE_KMS_MODE=simple`（隔離 atomic-KMS resume 路徑，見
  drm/i915/kernel#16825），或用 `busctl monitor` 監看
  `org.gnome.SettingsDaemon.Power` 是否有 resume 後再度關閉螢幕的事件
  （可證實使用者層再黑屏假說）。回報至 GNOME/mutter#4111。

---

## 📌 其他

* **找不到 Wi-Fi 7265**：`lspci -k | grep 7265` → 應綁定 `iwlwifi`，可重載 `sudo modprobe iwlwifi`。
* **指紋辨識**：HP Chromebook 13 G1 無指紋感測器（見
  [COMPATIBILITY.md](COMPATIBILITY.md)）；本 repo 未提供指紋安裝器，c640 專屬的
  指紋文件與程式碼不適用於 Chell。
* **更多**：見 `docs/pitfalls/01-safe-graphics-nomodeset.md`。
