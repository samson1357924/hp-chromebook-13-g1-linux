<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🛠️ 疑難排解與避坑 FAQ (Troubleshooting & Pitfall Guide)

> [!CAUTION]
> **指紋章節適用性**：§5–§8、§13 為 HP Pro c640 (Dratini) 歷史殘留，**HP Chromebook 13 G1 (Chell) 無指紋硬體**（見 [COMPATIBILITY.md](COMPATIBILITY.md)），請忽略；僅作 c640 交叉參考。Chell 相關章節為 §1–§4、§9–15。

本文整理了在 **HP Chromebook 13 G1 (Google `chell`)** 安裝與使用 Linux 時
最常遇到的十五大問題與根本解決之道。

---

## 🖥️ 顯示與螢幕問題 (Graphics & Display)

### 0. 安裝時選「Try or Install Ubuntu」黑畫面卡在 logo
* **根本原因**：`i915` KMS 驅動與 chell 韌體 GOP/VBT 時序相衝。
* **解決方法**：GRUB 選單選擇 **`Ubuntu (safe graphics)`** 或在開機參數手動加入 `nomodeset`。詳見 [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md)。

### 0.1 安裝後仍使用 simpledrm，無 i915 硬體加速 (`lsmod` 無 i915)
* **根本原因**：安裝程式將 `nomodeset` 殘留在 `/etc/default/grub`。
* **解決方法**：執行 `./scripts/fix-graphics.sh` 或手動移除 `nomodeset` 後更新 GRUB 並重開機。

### 0.2 開機時 i915 驅動已載入，但面板全黑屏（CDCLK 337.5MHz FIFO Underrun 陷阱）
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

### 1. 系統音效無聲 — 只剩 `Dummy Output`（kernel >= 6.16 的 UCM PCM 索引錯配）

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

### 1.1 內建麥克風 (DMIC) 無聲或裝置消失

* **根本原因**：與上方相同的 UCM PCM 索引問題——DMIC 擷取引用 `hw:${CardId},2`，但 kernel >= 6.16 只暴露 device `0`；安裝器也會把 `,2` 改寫為 `,0`。
* **檢查／解決方法**：

  ```bash
  sudo ./audio/install-audio.sh --install      # 同時修 DMIC CapturePCM 索引
  wpctl status                                 # Sources: Internal Digital Mic (DMIC)
  arecord -D plughw:DMIC,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav
  aplay -D plughw:SSM4567,0 /tmp/mic.wav       # 或用其他裝置檢視 WAV
  ```

  `dmesg` 的 DMIC NHLT 警告 `Endpoint format configuration not found` 無害。

### 2. 登入後喇叭音量極低或無聲

* **根本原因**：登入時 WirePlumber 會還原它儲存的節點音量（實測低至 `0.06`）並寫回 `DSP Volume`，覆蓋安裝器設定；重裝/重啟後 `Left/Right Master` 也會重置到 `15/255 (-65dB)`、`DSP Volume` 回到 `0`，等效靜音但開關顯示 `[on]`。
* **檢查**：`wpctl get-volume @DEFAULT_AUDIO_SINK@`（diagnose 腳本在低於 `0.2` 時警告）。
* **解決方法**：持久旋鈕是 `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5`；若 mixer 本身被重置，再重跑 `sudo ./audio/install-audio.sh --install`（會設 `Left/Right Master 191`、`DSP 1500000000` 並 `alsactl store`）。

### 3. 耳機插入後喇叭仍出聲，或無法自動切換

* **解決方法**：重新啟動當前使用者的 WirePlumber 服務：

  ```bash
  systemctl --user restart wireplumber
  ```

### 4. 從休眠 (Sleep/Resume) 喚醒後音效啞音

* **解決方法**：

  ```bash
  systemctl --user restart wireplumber pipewire
  ```

---

## 🖐️ 指紋辨識問題 (Fingerprint) — c640 專屬，Chell 不適用

### 5. 執行 `fprintd-enroll` 提示 `/dev/cros_fp: Permission denied`

* **根本原因**：當前使用者尚未加入 `plugdev` 群組，或 udev 權限規則未重新載入。
* **解決方法**：

  ```bash
  sudo usermod -aG plugdev "$USER"
  sudo cp fingerprint/60-cros-fp.rules /etc/udev/rules.d/
  sudo udevadm control --reload-rules && sudo udevadm trigger --subsystem-match=misc
  ```

  *(完成後請登出並重新登入)*

### 6. 開機登入時指紋無效，但鎖定螢幕與 `sudo` 可以用指紋解鎖

* **根本原因**：這是 Linux 桌面（如 GNOME / GDM）的安全性架構設計。**GNOME
  Keyring (儲存 Wi-Fi 密碼、瀏覽器密碼之鑰匙圈) 需要使用者的明文密碼進行解密**。
* **解決方法**：冷開機首次登入需輸入一次密碼以解鎖 Keyring，之後的所有鎖定螢幕
  (`Super + L`)、休眠喚醒、PAM 授權與 `sudo` 均可直接秒按指紋。

### 7. 重開機後指紋完全失效（`command failed: UNAVAILABLE` / `INVALID_PARAM`）

* **症狀**：重開機之後，GDM 登入、鎖定螢幕 (`Super + L`)、`sudo` 或任何
  `fprintd-verify` 都不再辨識指紋；`journalctl -u fprintd` 顯示
  `Device reported an error during verify: command failed: UNAVAILABLE`
  （首次嘗試有時會是 `INVALID_PARAM`）。
* **根本原因（分兩層）**：
  1. **協定層** —— FPC1025 Match-on-Chip 感應器由 ChromeOS FPMCU 驅動。FPMCU 上有兩個東西：
     **seed 與 user context (`user_id`)**，兩者都在 FPMCU 的 **RAM（不是 flash）** 裡：seed（與
     `SEED_SET` 旗標）只在*暖*重開機（FPMCU 持續供電）時保留，*冷*重開機會遺失、由主機從
     `/var/lib/fprint/crfpmoc.key` 重新送 `FP_SEED`。crfpmoc driver 的 keys 交握包含一個
     `FP_CONTEXT` 步驟，它會 (1) 重新建立加解密 context，並 (2) 觸發 FPMCU 感應器的
     reset/open（`fp_sensor_open`，約 175 ms）把感應器重新初始化。若該步驟在「seed 已設」時被跳過，
      重開機後感應器就停在未初始化狀態，所有模板操作都會回傳 `EC_RES_UNAVAILABLE`。此問題由某個舊版
      driver（「seed 已設時直接跳到 KEYS_DONE」的那一版）引入。另一個潛在 bug 是 `RESET_SENSOR` 與
     `FP_MODE_FINGER_UP` 的模式衝突（會噴 `INVALID_PARAM`），已在下 `FP_CONTEXT_ASYNC` 前先發
     `FP_MODE=0` 清除模式來修掉。兩者都已在目前的 driver 修好（`crfpmoc_keys_enc_status_cb` 現在
     跳到 `KEYS_CLEAR_MODE`，這是 `KEYS` 子狀態機新增的一步）。
  2. **資料層（為什麼必須重新註冊）** —— 每個模板的解密金鑰是由 seed + 每模板 salt 推導出來的，
     對應 Chromium 自己的設計：`HW_Key = HKDF(SBP_Src_Key, TPM_Seed, User_Salt, User_ID)`
     （<https://chromium.googlesource.com/chromiumos/platform/ec/+/HEAD/docs/fingerprint/fingerprint-authentication-design-doc.md>）。
     在**壞掉**的那版 driver 下註冊的模板，一旦感應器/context 的帶起流程——或
     `/var/lib/fprint/crfpmoc.key` 裡的 seed——改變，就可能無法解密。`user_id` **並不存在模板裡**，
     所以那些模板無論怎麼改 driver 都永遠無法復原。每次 open 都重新建立 context 是*正確*的修法
     （呼應 Chromium 的 `biod` 在每次上傳前都會 `SetContext`），但它意味著壞版 driver 的舊模板必須
     重新註冊。（註：目前的 crfpmoc driver 送的是 zero context，所以實際綁定只是 seed + 每模板 salt。）
* **解決方法**：
  1. 確認已安裝含兩項修復的 crfpmoc（driver 時間晚於 2026-08-15）；必要時重跑
     `fingerprint/install-fingerprint.sh`，再 `sudo systemctl restart fprintd`。
  2. **必須重新註冊指紋 —— 舊模板永久無法解密**：

     ```bash
     fprintd-delete "$USER"
     fprintd-enroll "$USER"
     ```

     （依提示重複按壓同一根手指；像之前一樣把兩隻拇指 / 食指都註冊起來。）
  3. 重新註冊後，跨重開機都能正常驗證，因為新模板是用目前穩定的 seed 檔加密的。
     **絕對不要刪除或重新產生 `/var/lib/fprint/crfpmoc.key`**（必須保持 `root:root`、`0600`）
     ——一旦遺失或權限錯誤，就得冷重開機或重新註冊才能恢復。

### 8. 兩套指紋程式搶佔 `/dev/cros_fp`

* **根本原因**：同一時間只應由一個程式驅動 FPMCU。本專案使用 crfpmoc libfprint driver
  （由 `fprintd` 使用）。另一套專案 **ChocolateLoverRaj/rust-fp**
  （`/usr/local/bin/rust-fp-dbus-interface` 及其 `rust-fp-dbus-interface.service`）
  也會開啟 `/dev/cros_fp`。由於 seed/context/模板是 FPMCU 上的單一全域狀態，兩個程式同時下達
  `EC_CMD_FP_SEED` / `EC_CMD_FP_CONTEXT` / enroll / verify 會互相汙染對方的加解密 context 與解鎖狀態。
* **解決方法**：只保留一套。若已安裝 rust-fp，停用它並改用 crfpmoc：

   ```bash
   sudo systemctl disable --now rust-fp-dbus-interface.service
   sudo systemctl restart fprintd
   ```

   （或移除 rust-fp 的 binary 與 service 後重開機。）

---

## ⌨️ 鍵盤與輸入問題 (Keyboard)

### 9. 頂排功能鍵（上一頁/重新整理/亮度/音量）按了無反應

* **根本原因**：系統缺少 `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` 掃描碼映射。
  預設映射提供 Back、Forward、Refresh、Fullscreen/F11、Overview/Scale、亮度、靜音與音量鍵，本身不產生 F1-F10。（#42 閘門：見下方「安裝被拒絕」）
* **解決方法**：

  ```bash
  ./setup.sh --keyboard
  ```

### 10. 想要 F1-F10、用 Search+Backspace 產生 Delete，或將 Search 鍵設定為「短按 CapsLock、長按 Super/Meta」

* **解決方法**：先安裝並套用 hwdb 頂排映射（`./setup.sh --keyboard`），因為 keyd 設定綁定 hwdb 鍵名。再依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) 的正式流程操作（中文版：`keyboard/README.zh-TW.md`）：唯讀檢查、決策關卡（全新安裝時，`chell.conf` 已存在表示停止——不要覆寫它；既有的唯一擁有者設定只能經由「更新既有安裝」小節更新；只有萬用字元的 `default.conf` 不衝突）、唯一快照、啟用前驗證、現行 invocation 驗證與完整還原。流程會將選用設定安裝為 `/etc/keyd/chell.conf`，不會取代 `/etc/keyd/default.conf`；遷移時會先備份該檔案，只移除 Chell 的 id 行。
* **行為**：按住 Search 時會立即作為 Meta/Super（`overload(meta, capslock)` + `[global] overload_tap_timeout=200`：輕觸 → CapsLock、按住 → Meta 層）；短於 200 ms 且按住 Search 期間未按其他鍵的輕觸才送出 CapsLock（≥200 ms 或期間按過其他鍵則不會）。Search+頂排無論放開順序都會產生 F1-F10；單按頂排鍵則保留其多媒體/動作鍵。在同一 `[meta:M]` 層中，按住 Search/Meta + Backspace → `Delete`（此綁定在 `cros.conf` 中預設啟用）；單按 Backspace 仍為 Backspace。
* **選用的左側 Alt+Backspace → `Delete`（預設未啟用）**：絕不直接編輯 `/etc/keyd/` 下的生效中檔案，也絕不將 repo 的 `cros.conf` 複製覆寫至既有或已客製化的設定。請只依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md)（中文版：`keyboard/README.zh-TW.md`）的自包含「更新既有安裝」小節操作：它只暫存並驗證單一擁有者設定，只啟用該檔案；配對存在時取消兩行註解，配對缺失時依小節所述新增或合併 `[alt:A]` 區塊（本機 `backspace` 綁定衝突時停止）；它保留已記錄的服務狀態（已停止或 disabled 的服務不會僅因更新而被 enable 或啟動，即時驗證延至下次啟動時依當時的服務狀態判斷：active 則驗證、仍 inactive 則延後、`failed`／未知或原 active 現已停止則失敗並還原）、驗證新的現行 invocation 仍匹配同一擁有者，並在出錯時只還原該擁有者。不要以安裝或遷移的啟用／還原步驟替代它；還原經由同一小節進行。它可與 Search 綁定共存，右側 Alt／AltGr（`rightalt`／`altgr`）維持不變。取捨：左側 Alt+Backspace 在終端機中通常是刪除前一個字，因此啟用後會在內建鍵盤上全系統取代該行為。
* `k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分。USB/藍牙外接鍵盤有不同 id，會保有自己的設定；任何宣稱 `0001:0001` 的其他 AT 鍵盤（例如 PS/2、uinput）也會符合。
* **裝置探索／日誌證據**：若不清楚內建鍵盤的 device id，先停止 `keyd`（`sudo systemctl stop keyd`），執行 `sudo keyd.rvaiya monitor`（Debian/Ubuntu 套件）或 `sudo keyd monitor`（原始碼編譯），按下 Search 與任一頂排鍵，記下**完整**的 device id，再執行 `sudo systemctl start keyd`。若要查看目前服務 invocation 的日誌，請使用 `journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"`。
* `keyd check` 需 keyd >= 2.6。`keyd.rvaiya` 是 Debian/Ubuntu 的**套件**執行檔（服務仍名為 `keyd`）；原始碼編譯會安裝 `keyd` 於 `/usr/local/bin/keyd`，因此該處適用 `keyd check ...`。Ubuntu 26.04 內建 2.5.0，指令會印出用法並以 0 結束，但**不會驗證任何內容** — 正式流程的備援步驟已涵蓋此情況。
* X11 使用者在重啟 `keyd` 後可能需重新套用 `setxkbmap`。若設定錯誤導致無法打字，keyd 的緊急序列（同時按住 `Backspace` + `Escape` + `Enter`）**只是緊急停止**：不會還原檔案，且服務仍啟用時，下次啟動／開機仍會載入壞設定。請先保留 root shell 或第二個 TTY。

---

## 🔋 電源管理與待機問題 (Power & Suspend)

### 11. 蓋螢幕休眠一整夜耗電過多 (超過 5~8%)

* **根本原因**：Intel 7265 Wi-Fi 背景喚醒 (WoWLAN) 或 PCIe ASPM 節能未完全
  啟用，導致 SoC 無法進入低功耗 Package C10 (SLP_S0#) 狀態。
* **解決方法**：
  1. 停用 Wi-Fi 睡眠喚醒：

     ```bash
     sudo iw phy phy0 wowlan disable
     ```

  2. 在 `/etc/default/grub` 中的 `GRUB_CMDLINE_LINUX_DEFAULT` 加上 `pcie_aspm=force`，並執行 `sudo update-grub`。
  3. 安裝 `tlp` 或 `power-profiles-daemon` 管理省電狀態。

### 12. 蓋上螢幕筆電不會休眠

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

### 13. 休眠喚醒後（或鎖定後立刻）鎖定畫面沒有指紋提示

* **症狀**：盒蓋休眠後打開（或鎖定後馬上操作），解鎖畫面**沒有指紋提示、
  碰觸感應器無效**。按 `Esc` 重新進入登入畫面後指紋恢復正常。
* **根因**：兩個 PAM worker 的裝置 Claim 競賽。解鎖時 GDM **同時** fork
  `gdm-password` worker 與 `gdm-fingerprint` worker，兩者的 PAM stack 原本都
  含 `pam_fprintd`：`gdm-password` 從 `common-auth` 引入（fprintd profile 經
  `pam-auth-update` 啟用時），`gdm-fingerprint` 則有
  `auth required pam_fprintd.so`。fprintd 一個裝置只允許**一個 Claim**；
  password worker 先 fork、先搶到，fingerprint worker 收到
  `Authorization denied ... Device was already claimed`，整個 fingerprint
  服務失敗，GNOME Shell 便隱藏指紋提示。休眠後重認證在喚醒後 ~400ms 就開始，
  使競賽結果變成必然。
* **證據**：

  ```text
  fprintd: Authorization denied to :1.142 to call method 'Claim' for device
  'ChromeOS Fingerprint Match-on-Chip': Device was already claimed
  ```

  上游追蹤：GNOME/gdm#1071、libfprint/fprintd#214、
  GNOME/gnome-shell#7791（至 2026-08 皆未修復）。
* **解決方法（2026-08-18 起本專案安裝器已內建）**：讓 `pam_fprintd` **不要
  出現在 `common-auth`**，指紋只在 sudo 啟用（`/etc/pam.d/sudo` 加入
  `auth sufficient pam_fprintd.so`）。GDM 登入畫面與鎖定畫面仍透過專屬的
  `gdm-fingerprint` PAM 服務運作，從此必定搶到 Claim。

  ```bash
  # 安裝器實際執行的動作：
  sudo pam-auth-update --remove fprintd
  sudo sed -i '/^@include common-auth$/i auth sufficient pam_fprintd.so max-tries=1 timeout=10' /etc/pam.d/sudo
  ```

  *（這也消除了 sudo 的競賽窗口——見第 8 節「單一 stack」原則。）*
* **手動復原（舊安裝適用）**：按 `Esc` 取消失敗的解鎖回合再重新解鎖——
  新 worker 會乾淨地重新 Claim。或先執行 `sudo systemctl restart fprintd`
  再解鎖。
* **PAM 修復後的殘留問題（喚醒後 FPMCU open 立即失敗）**：即使競賽已消除，
  喚醒後的**第一次**解鎖仍可能失敗：claim 成功但 crfpmoc 的**裝置 open 瞬間
  失敗**（S3 喚醒後頭 ~2 秒 EC/FPMCU 通道尚未就緒），`pam_fprintd` 回傳錯誤、
  Shell 不顯示指紋提示（此情況沒有 `already claimed` 日誌——2026-08-19 以
  `G_MESSAGES_DEBUG=fprintd` 證實：只有 `claiming the device: 0`、沒有
  `claimed device 0`）。本專案提供兩道互補的修復：
  1. **驅動層 open 重試（真正的修復，2026-08-19 起）**：audited `crfpmoc`
     驅動在喚醒後 EC 通道回報 I/O 或 EC 錯誤時，以有限預算
     （`CRFPMOC_OPEN_MAX_RETRIES` × 500ms）重試 open SSM。正常 open 第一次
     即成功、**零額外延遲**；只有失敗的 open 才會等待。
  2. **system-sleep hook 衛生機制**：`fingerprint/systemd/fprintd-sleep.sh`
     在睡前停止 fprintd，確保喚醒後一定是全新 daemon。

  盒蓋測試後驗證：

  ```bash
  journalctl -b -e -u fprintd | grep -E "claim|open|retry"
  # 預期：喚醒後第一次 claim 就出現 "claimed device 0"
  #       （若 EC 通道需要時間，才會看到 "retrying" 行）
  ```

  *（若仍失敗：在 fprintd.service drop-in 暫時加
  `Environment=G_MESSAGES_DEBUG=fprintd`，再重複盒蓋測試以捕捉驅動錯誤。）*

### 14. 開蓋喚醒後螢幕全黑（需按鍵/點擊才亮）

* **症狀**：盒蓋休眠（`[s2idle] deep`，s2idle 預設）後打開，系統已喚醒（`PM: suspend exit`）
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

### 15. 電池充過 85%（預設 90%）或出現 `ERROR: Old EC doesn't support sustainer`

* **症狀**：下達 `ectool chargecontrol normal 80 90` 出現 `ERROR: Old EC doesn't support sustainer`，
  或是系統在重開機、休眠喚醒後充超過 85%（預設 90%）。
* **根本原因**：
  1. HP Chromebook 13 G1 (Chell) 搭載 ChromeOS EC v1 韌體 (`chell_v1.9.425`)。EC v1 僅支援硬體狀態切換
     (`normal`, `idle`, `discharge`)，韌體內部不支援自動維持百分比區間的 Sustainer 演算法。
  2. 在 休眠期間或剛開機時，缺乏喚醒鉤子與開機提早啟動會留下暫態空窗，導致短暫以預設 normal 模式充電。
* **解決方案**：
  1. 使用專案強化後的 `c640-battery-limit.service` 與 `c640-ec-sleep.sh`：

     ```bash
     ./ec/install-ec.sh --enable-battery-limit
     ```

  2. 該服務採用守護程式 (`battery-daemon 90`) 搭配 `sysinit.target` 開機提早啟動與 `systemd-sleep` 喚醒鉤子，
     主動下達 0 mA AC 旁路 (`idle` / `inhibit-charge`)，無需依賴 EC Sustainer 即可精準控電。
  3. 執行 `c640-ec-control status` 或 `ectool battery` 驗證（目前充電電流應為 `0 mA`）。

---

## 📌 其他 (Other)

* **安裝被拒絕：「refusing to mutate unverified hardware」**：#42 DMI 閘門會阻擋系統變更，除非偵測到精確層級的 Chell DMI（`product_name` 為 Chell（任何廠商），或 `HP Chromebook 13 G1` 且廠商為 HP 家族錨定變體（包含 `HP`／`Hewlett-Packard` 前綴變體）；僅當 product 為空或泛用值時才以 board 判斷）；相關的 Lars／Glados 硬體（鍵盤除外）會被阻擋（見下）；診斷（`--check`）與解除安裝／還原仍可使用。若刻意要在其他機器上使用裝置專屬設定，請改用 `--allow-unverified` 或 `CROS_ENABLEMENT_ALLOW_UNVERIFIED=1`（例如 `./setup.sh --all --allow-unverified`）。只安裝鍵盤時，僅當 `sys_vendor`＋`product_name` 符合已出貨 hwdb 規則（Google 的 Chell／Glados／Lars／Dratini／Hatch；HP／Hewlett-Packard 的 Chell、`HP Chromebook 13 G1`、c640）才不需 opt-in——僅憑 board／family 判斷為 Lars／Glados 並不符合資格；原始 `sys_vendor`／`product_name` 的大小寫與連字號也必須符合已出貨 hwdb 規則（例如 `Lars` 而非 `lars`、`Hewlett-Packard` 須含連字號），其他拼法需 `--allow-unverified`。`CROS_DMI_DIR` 測試替身視為模擬來源（非真實 DMI 來源），執行真實安裝同樣需要 `--allow-unverified`（dry-run 預覽則可免）。請將旗標放在 `sudo` 之後（`sudo ./setup.sh --all --allow-unverified`）；`VAR=1 sudo ...` 會被預設 sudoers 的 `env_reset` 剝除（請使用旗標，或 `sudo env VAR=1 ...`，例如 `sudo env CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 ./setup.sh --all`）。
