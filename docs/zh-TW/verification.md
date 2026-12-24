<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

[English](../verification.md) | [繁體中文](verification.md)

# ✅ 實測驗證矩陣 (HP Chromebook 13 G1 - chell)

## 實測環境

| 項目 | 數值 |
| :--- | :--- |
| **裝置** | HP Chromebook 13 G1 (board `chell`, SKU 10467908) |
| **主機板** | `chell` 1.0, MrChromebox 2606.1, m7-6Y75 |
| **作業系統** | Ubuntu 26.04.1 LTS, Wayland, kernel 7.0.0-44-generic（2026-12-08 鍵盤）、7.0.0-38-generic（2026-10-19 音訊）、7.0.0-30-generic（2026-08-29）、7.0.0-14-generic（2026-08-15 baseline） |
| **顯示** | `i915` 已啟用（CDCLK 450MHz、FIFO 近零 — 近 3 次啟動 0 次，9 boots 內偶發單次 `FIFO`/`Atomic`），`nomodeset` 已移除（`scripts/fix-graphics.sh`） |
| **音訊** | AVS SSM4567/NAU8825/DMIC, PipeWire 1.6.2 / WirePlumber 0.5.13、alsa-ucm-conf 1.2.15.3-1ubuntu1.7 |
| **網路** | 7265 AC, wlp1s0 |
| **EC** | `/dev/cros_ec` + `/dev/cros_pd` 存在，`chell_v1.9.425` |

## 已驗證（2026-12-08）

* **鍵盤頂排** — 於本機 Chell 以 EVIOCGKEYCODE 讀取 keycode 表（Ubuntu 26.04.1 LTS、kernel `7.0.0-44-generic`、DMI Google/Chell；EVIOCGKEYCODE 需要 root）。檢查工具位於另一個 C640 專案（[hp-pro-c640-chromebook-linux](https://github.com/samson1357924/hp-pro-c640-chromebook-linux)，固定 commit `8806261099aaa040114d91d876ceb30698d445dc`，檔案 `keyboard/tests/check-top-row-hwdb.py`）。請在本 repo 根目錄執行：

  ```bash
  sudo python3 <c640-repo>/keyboard/tests/check-top-row-hwdb.py \
    --device /dev/input/by-path/platform-i8042-serio-0-event-kbd \
    --fixture keyboard/tests/hwdb-top-row-scancodes-chell.tsv
  ```

  固定版本的 C640 檢查工具若失敗，提示會指向 C640 安裝器的 `--with-keyd`；在 Chell 上請改用 `./setup.sh --keyboard`。

  結果：`keyboard/tests/hwdb-top-row-scancodes-chell.tsv` 十列全數 OK（`0xea`→`KEY_BACK`、`0xe9`→`KEY_FORWARD`、`0xe7`→`KEY_REFRESH`、`0x91`→`KEY_F11`、`0x92`→`KEY_SCALE`、`0xee`→`KEY_BRIGHTNESSDOWN`、`0xef`→`KEY_BRIGHTNESSUP`、`0xa0`→`KEY_MUTE`、`0xae`→`KEY_VOLUMEDOWN`、`0xb0`→`KEY_VOLUMEUP`）— `MAPPING_CHECK=PASS`、`RESULT=PASS`，結束碼 0。`udevadm info /dev/input/by-path/platform-i8042-serio-0-event-kbd | grep KEYBOARD_KEY` 顯示十個 hwdb 屬性皆已套用：`KEYBOARD_KEY_91=f11`、`KEYBOARD_KEY_92=scale`、`KEYBOARD_KEY_a0=mute`、`KEYBOARD_KEY_ae=volumedown`、`KEYBOARD_KEY_b0=volumeup`、`KEYBOARD_KEY_e7=refresh`、`KEYBOARD_KEY_e9=forward`、`KEYBOARD_KEY_ea=back`、`KEYBOARD_KEY_ee=brightnessdown`、`KEYBOARD_KEY_ef=brightnessup`。

  這證明與不證明什麼：它檢查的是 kernel/udev 的轉譯表，不是 `evtest`，也不是實體按鍵擷取——無法證明 firmware 在真實按下時送出什麼。十一項頂排/Search 中有七項本來就等於 kernel `atkbd` 預設（`0xea`、`0xe9`、`0xe7`、`0xa0`、`0xae`、`0xb0` 與 `0xdb`→`KEY_LEFTMETA`）；真正依賴 hwdb 的映射是 `0x91`、`0x92`、`0xee`、`0xef`。`0xdb`（Search）來自 kernel `atkbd` 預設表，不是本 repo 的 hwdb（EVIOCGKEYCODE 讀到 `0xdb`→keycode 125 = `KEY_LEFTMETA`）。若要取得原始 `MSC_SCAN`（firmware 實際送出的值），請先停止 `keyd`，再使用檢查工具的 `--scan` 模式（或不加 `--grab` 的 `evtest`）。
* **keyd F1-F10 + Search+Backspace Delete** — Search 為 `overload(meta, capslock)` 搭配 `[global] overload_tap_timeout=200`（輕觸 → CapsLock、按住 → Meta 層）。在該 `[meta:M]` 層中，按住 Search/Meta + Backspace → `Delete`（單按 Backspace 仍為 Backspace）；選用的左側 Alt+Backspace → `Delete` `[alt:A]` 區塊預設註解未啟用（取消兩行 `# [alt:A]` 與 `# backspace = delete` 的註解即可啟用；可與 Search 綁定共存；右側 Alt／AltGr（`rightalt`／`altgr` 層）維持不變，未啟用；啟用後會在內建鍵盤上取代終端機刪除前一個字的左側 Alt+Backspace — 見 [keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)）。靜態設定測試（`bash tests/keyboard-keyd-test.sh`，230 項檢查通過）加上 `tests/keyd/` 中 keyd v2.6.0 `test-io` 行為測試 fixture — test-io 涵蓋 F1-F10 層與 Delete 和弦（`search-backspace-delete`、`search-backspace-delete-fast`、`search-backspace-delete-search-released-first`、`search-backspace-delete-no-stuck-modifier`、`backspace-alone`、`alt-backspace-passthrough`（最後一項證明預設未啟用：左側 Alt 穿透、無 `Delete`）；預設行為測試套件 20 項通過（keyd v2.6.0 於 CI；同一擴充矩陣亦於 2026-12-09 在本機以 v2.5.0 驗證），另有單獨標示的啟用左側 Alt 暫存設定 suite（`tests/keyd-alt-enabled/`）5 項通過（另加 2 項共存重跑），絕不併入該 20 項）；Delete 另外經靜態測試。不主張 Delete 經 `evtest` 擷取、實體按鍵或即時 daemon 驗證，F1-F10 層也仍未經 keyd daemon 或實體按鍵測試。

## 已驗證（2026-10-19）

* **音訊（喇叭 + 麥克風）** — `audio/install-audio.sh` 修補發行版 UCM 後（因應 kernel >= 6.16 AVS 重新編號的 PCM 索引 `,1`／`,2` -> `,0`）：`wpctl status` sink `* Built-in Speakers (SSM4567)`（vol 0.50）+ source `* Internal Digital Mic (DMIC)`（vol 0.55）；`pw-link -io` 顯示 `avs_ssm4567 ...HiFi__Speaker__sink:playback_FL/FR` 與 `avs_dmic ...HiFi__Mic__source:capture_FL/FR`；`pw-dump` 作用中 profile `HiFi: Speaker: sink` / `HiFi: Mic: source`；`aplay -D hw:SSM4567,1` 報 ENOENT（此 ENOENT 在修復前後都會出現，因為 kernel >= 6.16 只暴露 device 0，不能作為判別；請看 `wpctl status` 與 UCM 的 `hw:\\${CardId},`）；DMIC `pw-record` 錄音非靜音（`max_volume` ≈ -15 dB，2026-10-19 場次；隨環境而異）；喇叭經使用者確認可聽；`aplay -l` 顯示 `AVS I2S SSM4567` / `AVS I2S NAU8825` / `AVS HDMI`（前兩者僅 PCM device `0`；HDMI 保留 device `0`-`2`）與 `arecord -l` 顯示 `AVS DMIC`（PCM device `0`）
* **音訊注意事項** — `alsa-ucm-conf` 套件更新會覆寫已修補的 HiFi 檔並重現 `Dummy Output` 故障；請重跑 `sudo ./audio/install-audio.sh --install`。耳機插拔自動切換尚未重新驗證

## 已驗證（2026-08-29）

* **EC** `/dev/cros_ec` + `/dev/cros_pd` 存在（`cros_ec_lpcs` LPC，mec1322）
* **音訊** 3 卡經 `aplay -l`，wpctl sinks/sources 正常（SSM4567/NAU8825/DMIC）
* **Wi-Fi/BT** iwlwifi/btusb 已綁定並連線
* **顯示** `i915` 已綁定（`/sys/class/drm/card1/device/driver -> i915`、`glxinfo` `Mesa HD 515`、`direct rendering: Yes`、`xrandr` `3200x1800@60 361.31MHz`、`i915.enable_psr=0 fbc=0 dc=0`、`journalctl -k` FIFO 近零 — 近 3 次啟動 0 次，9 boots 內偶發單次 `FIFO`/`Atomic`，不再連發）
* **鍵盤背光** `/sys/class/leds/chromeos::kbd_backlight`（`cros_kbd_led_backlight`，max 100）— 已實測 `echo 0/100 > brightness` 與 GNOME `org.gnome.SettingsDaemon.Power.Keyboard` `StepUp/StepDown/Toggle`（每級 +5，Toggle 熄滅），`systemd-backlight@leds:chromeos::kbd_backlight.service` active，`c640-ec-control kblight [PCT]` + udev `61-chromeos-kbd-backlight.rules`（`TAG+="uaccess"` + `GROUP plugdev MODE="0660"`）已部署
* **螢幕背光** `/sys/class/backlight/intel_backlight` 存在（max 187）經 `i915`
* **指紋** — 無硬體（N/A，Chell 無感測器）
* **電池 85% 保護（預設 90%）** — `c640-ec-control` + `c640-battery-limit.service` 已實測（`inhibit-charge` 0 mA 旁路 + 休眠喚醒鉤子，`BATTERY_LIMIT=85` 本機設定）

## 尚未驗證 / 需修復

* **SSM4567 BootSequence 增益修補（#90，待完整實機驗證）** — 上述 `2026-10-19` 音訊驗證僅涵蓋 PCM 索引修正與麥克風／喇叭輸出。頂層 `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` 的 `BootSequence` `255` -> `191` 增益修補（`2026-12-22` 加入，於 PR #91 強化）已由 hermetic 測試覆蓋，並已實作依 `avs_ssm4567` driver 解析卡 ID；部分實機檢查（`alsactl init 3`［卡號 `3` 為單次 session 動態值］與 `--check`／`diagnose-audio.sh`）追蹤於 PR #91 留言，完整冷開機、帶已儲存狀態的一般重開機、重新登入／WirePlumber 重啟、`obsolete_card_names=1` 實機驗證（卡 ID 與增益修補）與實際聽感驗證仍待完成。`alsa-ucm-conf` 套件更新也可能將 `BootSequence` Master 還原為 `255`（+24 dB），更新後請重跑 `sudo ./audio/install-audio.sh --install`。
* **觸控板手勢**、**休眠喚醒（[s2idle] 預設）**、**Type-C DP** 未完整功能測試（驅動已綁定）

詳見 `docs/verification.md` 英文版對照。
