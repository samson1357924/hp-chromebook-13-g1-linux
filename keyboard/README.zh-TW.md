<!-- markdownlint-disable MD013 -->

# 鍵盤頂排映射（HP Chromebook 13 G1）

ChromeOS 裝置以專用頂排動作鍵取代傳統
F1-F12 鍵。在標準 Linux 下，這些鍵可在
kernel/硬體層以 `systemd-hwdb` 映射，或在輸入守護程式層以
`keyd` 映射。預設 `systemd-hwdb` 映射只送出 ChromeOS/多媒體動作 —
本身不送出 F1-F10；那些來自選用的 `keyd` 設定。

---

## 🎹 頂排按鍵映射參考

| 實體位置 | ChromeOS 圖示 | AT Scancode | Linux hwdb Keycode | 單按（預設） | 按住 Search/Meta（`keyd`） |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **頂排 1** | ◀（上一頁） | `KEYBOARD_KEY_ea` | `KEY_BACK` | 上一頁 | `F1` |
| **頂排 2** | ▶（下一頁） | `KEYBOARD_KEY_e9` | `KEY_FORWARD` | 下一頁 | `F2` |
| **頂排 3** | ⟳（重新整理） | `KEYBOARD_KEY_e7` | `KEY_REFRESH` | 重新整理 | `F3` |
| **頂排 4** | ⛶（全螢幕） | `KEYBOARD_KEY_91` | `KEY_F11` | 全螢幕（`F11`） | `F4` |
| **頂排 5** | ⧉（總覽） | `KEYBOARD_KEY_92` | `KEY_SCALE` | 總覽／縮放 | `F5` |
| **頂排 6** | 🔅（亮度降低） | `KEYBOARD_KEY_ee` | `KEY_BRIGHTNESSDOWN` | 亮度降低 | `F6` |
| **頂排 7** | 🔆（亮度提高） | `KEYBOARD_KEY_ef` | `KEY_BRIGHTNESSUP` | 亮度提高 | `F7` |
| **頂排 8** | 🔇（靜音） | `KEYBOARD_KEY_a0` | `KEY_MUTE` | 靜音 | `F8` |
| **頂排 9** | 🔉（音量降低） | `KEYBOARD_KEY_ae` | `KEY_VOLUMEDOWN` | 音量降低 | `F9` |
| **頂排 10** | 🔊（音量提高） | `KEYBOARD_KEY_b0` | `KEY_VOLUMEUP` | 音量提高 | `F10` |
| **Search／啟動器** | 🔍（Search） | `KEYBOARD_KEY_db`¹ | `KEY_LEFTMETA`¹ | Super/Meta | —（修飾鍵本身） |

¹ Kernel `atkbd` 預設（`db` → `KEY_LEFTMETA`）；本 repo 的 hwdb 沒有 `db` 項目。

「單按（預設）」欄是沒有 `keyd` 時的 `hwdb` 動作：
頂排鍵維持 ChromeOS/多媒體動作，Search 則是單純的 Super/Meta。
選用的 `keyd` 設定讓 Search 在按下的瞬間就成為 Meta/Super，
按住期間皆然，因此 Search+頂排無論放開順序都會送出 F1-F10（快速
和弦亦然），不送 CapsLock 也不送多媒體鍵。短於
200 ms 且按住 Search 期間未按其他鍵的輕觸也會送出 CapsLock；
達 200 ms 或期間按過其他鍵則不會。這種輕觸仍會
在 CapsLock 前送出短暫的 Super/Meta 按下+放開，因此 keyd 將
Meta 放開包在 Ctrl 按下/放開中（修飾鍵防護：Ctrl down → Meta up →
Ctrl up），降低桌面環境把它視為單純 Super 輕觸的機會；若 Ctrl 已
按住，防護無法套用，但輕觸仍會送出 CapsLock。
單按頂排鍵則保留其多媒體/動作鍵。

---

## 🛠️ 實作選項

### 選項 1：systemd-hwdb（建議且為預設）

無守護程式額外負擔、低延遲、原生 kernel 輸入映射。這是
預設映射：上一頁、下一頁、重新整理、全螢幕（`KEY_F11`）、總覽／縮放、
亮度降低/提高、靜音與音量降低/提高 — `hwdb`
本身不送出 F1-F10。

```bash
chmod +x keyboard/install-keyboard.sh
./keyboard/install-keyboard.sh
```

**選項**：

* `./keyboard/install-keyboard.sh --check`：檢查 hwdb 是否已部署。
* `./keyboard/install-keyboard.sh --dry-run`：預覽操作。
* `./keyboard/install-keyboard.sh --uninstall`：還原 hwdb 變更。

---

### 選項 2：`keyd` 守護程式（選用 — 按住 Search/Meta 取得 F1-F10）

`keyboard/keyd/cros.conf` 讓 **Search 鍵**在**輕觸時為 CapsLock**、
**按住時為 Super/Meta**。Search 在按下瞬間即為 Meta/Super，
按住期間皆然；Search+頂排會產生上表所列的 `F1-F10`，
無論放開順序（含快速和弦），不送 CapsLock 也不送多媒體
鍵。短於 200 ms 且按住 Search 期間未按其他鍵的輕觸
也會送出 CapsLock；達 200 ms 或期間按過其他鍵則
不會。輕觸的短暫 Super/Meta 按下+放開中，Meta 放開會
被包在 Ctrl 按下/放開中（修飾鍵防護：Ctrl down → Meta up → Ctrl up），
降低桌面環境把它視為單純 Super 輕觸的機會；若 Ctrl 已
按住則防護無法套用，但輕觸仍會送出 CapsLock。F11 不在
本 F1-F10 實作內：單按仍保留全螢幕動作（hwdb
回報 `KEY_F11`），該鍵只在按住 Search/Meta 時產生 `F4`。

`[ids]` 中的 `k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對
（Chell 的內建鍵盤）。這不是 Chell 的 DMI 身分：USB/藍牙
外接鍵盤有不同 id，會保有自己的設定。任何其他宣稱
`0001:0001` 的 AT 鍵盤（PS/2、uinput 等）也會符合。由於 hwdb 將
scancode `0x91` 映射為 `KEY_F11`，keyd 看到的全螢幕鍵是 `f11` — 因此
`[meta:M]` 段使用 `f11 = f4`，而不是 `fullscreen` 這類名稱。

0. 前置條件：安裝 `keyd`，先套用 hwdb 頂排映射（
   keyd 設定綁定 hwdb 鍵名），並在 repo 根目錄執行所有指令：

   ```bash
   # Ubuntu / Debian
   sudo apt install -y keyd  # or build from https://github.com/rvaiya/keyd
   # Arch Linux
   sudo pacman -S keyd
   # Fedora / other distros: no official keyd package - check your distro
   # repo or build from source: https://github.com/rvaiya/keyd

   ./setup.sh --keyboard   # or ./keyboard/install-keyboard.sh
   ```

   請在子 shell（`( ... )`）或專用的 root shell 中執行這些區塊：`exit 1`
   （例如檢查失敗後）會關閉執行它的 shell。

1. 記錄先前的服務狀態 — 還原（步驟 7）會用到：

   ```bash
   was_enabled=$(systemctl is-enabled keyd 2>/dev/null || true)
   was_active=$(systemctl is-active keyd 2>/dev/null || true)
   printf 'was_enabled=%s was_active=%s\n' "$was_enabled" "$was_active"
   # one of: enabled+active, enabled+inactive, disabled+active, disabled+inactive
   # in a fresh shell, re-enter the printed values before the rollback
   ```

2. 唯讀檢查：

   ```bash
   ls -l /etc/keyd/
   sudo grep -rn --include='*.conf' -e '\[ids\]' -e '0001' -e '^[[:space:]]*\*' /etc/keyd/ || true
   sudo grep -rn '^[[:space:]]*include ' /etc/keyd/ || true
   ```

   逐一檢視每個相符項：

   * keyd 每個裝置只套用**一份**設定（不會
     跨檔案合併）。
   * 不同檔案中的明確裝置 id 地位相同：由 readdir 順序
     決定誰生效。`keyd check` 無法偵測這點。
   * 只有萬用字元的 `default.conf`（`[ids]` 中為 `*`）**不**
     衝突：明確 id（rank 2）優先於萬用字元（rank 1）— 保留
     它，不要移動。
   * `include <file>` 指示可能從 `/etc/keyd` 以外
     的檔案載入 `[ids]`。若被 include 的檔案明確匹配 `0001:0001`，請優先
     編輯該被 include 的檔案（只移除相符的 id 行）。在 include 它的設定中
     覆寫（例如 `-0001:0001`）只有在 `include` 行**之前**出現才有效
     （keyd 會在第一個相符項返回）；不要刪除
     被 include 的檔案。

3. 在**任何修改前**先快照整個目錄：簡單安裝與遷移路徑都
   需要它來還原。請使用唯一目錄，若建立或複製失敗就
   立即中止：

   ```bash
   snap=$(sudo mktemp -d /etc/keyd.bak.XXXXXXXX) || { echo "snapshot dir failed; nothing changed" >&2; exit 1; }
   sudo cp -aT /etc/keyd "$snap" || { sudo rm -rf "$snap"; echo "snapshot failed; nothing changed" >&2; exit 1; }
   sudo touch "$snap/.complete"
   echo "Snapshot: $snap"   # record this path for rollback
   ```

   `mktemp` 保證路徑唯一；時間戳可能在同一秒內重複，
   而 `cp -a` 會因此再巢狀複製一份。絕不 `rm -rf` 較舊的
   快照。`.complete` 標記只在複製成功後寫入；
   沒有它的快照會被還原流程拒絕。

4. 決策關卡：

   * `/etc/keyd/chell.conf` 已存在 -> **停止**，不要覆寫。
     先比較它：

     ```bash
     diff keyboard/keyd/cros.conf /etc/keyd/chell.conf
     ```

     無輸出表示已安裝；有任何輸出表示
     已客製化：保留客製內容並刻意合併（步驟 5b）。
   * 沒有其他檔案明確匹配內建鍵盤（`0001:0001`）->
     簡單安裝（步驟 5a）。
   * 其他檔案明確匹配 `0001:0001`（或更短的 `0001` 前綴）
     -> 刻意遷移（步驟 5b）。

5. 安裝：

   a. 簡單安裝（沒有既有 `chell.conf`，也沒有其他明確匹配）：

      ```bash
      [ ! -e /etc/keyd/chell.conf ] || { echo "chell.conf exists; use the migration path" >&2; exit 1; }

      # fail if any other config explicitly matches the internal keyboard
      if sudo grep -rlE --include='*.conf' '^[[:space:]]*(k:)?0001(:0001)?([[:space:]]|$)' /etc/keyd/ 2>/dev/null | grep -v '/chell\.conf$' | grep -q .; then
        echo "another file explicitly matches the internal keyboard; use the migration path" >&2; exit 1
      fi

      # package binary on Debian/Ubuntu (the service is still `keyd`), else a source build
      if command -v keyd.rvaiya >/dev/null; then
        keyd.rvaiya check keyboard/keyd/cros.conf || { echo "check failed; not installing" >&2; exit 1; }
      elif command -v keyd >/dev/null; then
        keyd check keyboard/keyd/cros.conf || { echo "check failed; not installing" >&2; exit 1; }
      else
        echo "keyd not found" >&2; exit 1
      fi

      sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf && sudo systemctl enable keyd && sudo systemctl restart keyd
      ```

      `keyd check` 只檢查語法：無法偵測跨檔案的重複或同 rank id
      （步驟 2），因此步驟 6 的日誌檢查仍不可省略。
      兩種形式都需 keyd >= 2.6。`keyd.rvaiya` 是 Debian/Ubuntu
      的**套件**執行檔；原始碼編譯會安裝 `keyd`
      （`/usr/local/bin/keyd`），因此該處適用 `keyd check ...`。Ubuntu 26.04
      內建 keyd 2.5.0：該版本會印出用法並以 0 結束，但**不會驗證**
      任何內容 — 見步驟 8 的備援。

   b. 刻意遷移（其他 keyd 設定明確
      匹配內建鍵盤）：

   **1) 保留其他裝置**：先備份相符的檔案，再只移除
   或註解掉 Chell 相符的 id 行（例如 `k:0001:0001`，
   或更短的前綴 `k:0001`）。絕不刪除整個 `[ids]` 段或
   檔案：保留其他所有 id 與綁定。請記錄每個
   編輯過的檔案以供還原：

   ```bash
   changed=(/etc/keyd/default.conf)   # append every other file you edit
   [ ! -e /etc/keyd/default.conf.pre-chell ] || { echo "default.conf.pre-chell exists; move it away first" >&2; exit 1; }
   sudo cp -a /etc/keyd/default.conf /etc/keyd/default.conf.pre-chell || { echo "backup failed" >&2; exit 1; }
   sudoedit /etc/keyd/default.conf   # remove ONLY the 0001:0001 line
   ```

   **2) 暫存 Chell 設定**：若 `/etc/keyd/chell.conf` 已存在
   （例如已客製化），先保留它，並將仍需要的舊
   綁定合併到**暫存檔**中 — 絕不直接改動生效中的檔案：

   ```bash
   if [ -e /etc/keyd/chell.conf ]; then
     [ ! -e /etc/keyd/chell.conf.pre-migration ] || { echo "chell.conf.pre-migration exists; move it away first" >&2; exit 1; }
     sudo cp -a /etc/keyd/chell.conf /etc/keyd/chell.conf.pre-migration || { echo "backup failed" >&2; exit 1; }
   fi
   sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf.staged
   sudoedit /etc/keyd/chell.conf.staged   # merge the needed old bindings here
   ```

   若 `chell.conf` 不存在，以相同方式暫存 repo 設定：
   `sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf.staged`。

   **3) 驗證實際的暫存候選檔，只有通過才啟用**：

   ```bash
   if command -v keyd.rvaiya >/dev/null; then
     keyd.rvaiya check /etc/keyd/chell.conf.staged || { echo "check failed; not activating" >&2; exit 1; }
   elif command -v keyd >/dev/null; then
     keyd check /etc/keyd/chell.conf.staged || { echo "check failed; not activating" >&2; exit 1; }
   else
     echo "keyd not found; not activating" >&2; exit 1
   fi
   sudo mv /etc/keyd/chell.conf.staged /etc/keyd/chell.conf && sudo systemctl enable keyd && sudo systemctl restart keyd
   ```

   檢查失敗會在此中止：生效中的 `chell.conf` 未被更動，
   也沒有任何東西被啟用。

6. 驗證**現行 invocation**（不要看舊的日誌相符項）：

   ```bash
   journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)" | grep -E 'DEVICE: (match|ignoring)|[Ee]rror|failed'
   ```

   預期 `match 0001:0001:... /etc/keyd/chell.conf (AT Translated Set 2 keyboard)`。
   若其他檔案匹配，檢查它並只移除衝突的相符項
   （與步驟 5b 相同的遷移方式）；不要盲目移動整個檔案。

7. 還原 — 還原檔案與先前記錄的服務狀態：

   a. 必須有快照，並還原每個曾變更的檔案（當時
      不存在的檔案會再次移除）。沒有快照就
      拒絕刪除任何東西：

      ```bash
      snap=/etc/keyd.bak.XXXXXXXX   # the path printed in step 3
      [ -d "$snap" ] && sudo test -e "$snap/.complete" || { echo "snapshot missing or incomplete: $snap; restore the .pre-* copies by hand" >&2; exit 1; }

      # In a fresh shell set the files you edited, e.g.:
      #   changed=(/etc/keyd/default.conf)
      restore_files=(/etc/keyd/chell.conf ${changed[@]+"${changed[@]}"})
      for f in "${restore_files[@]}"; do
        case "$f" in
          /etc/keyd/*)
            rel=${f#/etc/keyd/}
            if sudo test -e "$snap/$rel"; then
              sudo cp -a "$snap/$rel" "$f"
            else
              sudo rm -f "$f"
            fi
            ;;
          *)
            echo "SKIP $f: outside the snapshot; restore its .pre-* copy" >&2
            ;;
        esac
      done
      sudo rm -f /etc/keyd/chell.conf.staged
      ```

      若完全沒有快照（例如程序在步驟 3 前就中斷），
      **不要刪除任何東西**：以手動備份
      （步驟 5b 的 `default.conf.pre-chell`、`chell.conf.pre-migration`）
      還原，並手動恢復服務狀態。

   b. 還原步驟 1 記錄的服務狀態（四種情況）：

      ```bash
      : "${was_enabled:?record it in step 1}"   # from `systemctl is-enabled keyd`
      : "${was_active:?record it in step 1}"    # from `systemctl is-active keyd`
      case "${was_enabled}-${was_active}" in
        enabled-active)    sudo systemctl enable keyd && sudo systemctl restart keyd ;;
        enabled-inactive)  sudo systemctl enable keyd && sudo systemctl stop keyd ;;
        disabled-active)   sudo systemctl disable keyd && sudo systemctl restart keyd ;;
        disabled-inactive) sudo systemctl stop keyd && sudo systemctl disable keyd ;;
        *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2 ;;
      esac
      ```

   c. 不要刪除較舊的快照。`sudo rsync -a --delete --exclude='/.complete' "${snap:?set snapshot path}/" /etc/keyd/` 僅作為最後手段提供精確狀態：它會刪除快照後建立的檔案，請先確認（並非必要）。見 [docs/zh-TW/UNINSTALL.md](../docs/zh-TW/UNINSTALL.md) 的還原章節。

8. keyd < 2.6 備援（`check` 不可用或不會驗證）：如上述安裝
   或暫存，重啟後立即檢查現行 invocation 的
   日誌，確認解析警告與匹配行。在 keyd 2.5 上此備援是**必要**的：
   `check` 會在不驗證的情況下以 0 結束，而遷移路徑
   （步驟 5b）已將候選檔移到定位，因此
   檢查關卡無法保護你：

   ```bash
   # a staged file is never read by keyd: move the candidate into place first
   if [ -e /etc/keyd/chell.conf.staged ]; then
     if [ -e /etc/keyd/chell.conf ]; then
       [ ! -e /etc/keyd/chell.conf.pre-fallback ] || { echo "chell.conf.pre-fallback exists; move it away first" >&2; exit 1; }
       sudo cp -a /etc/keyd/chell.conf /etc/keyd/chell.conf.pre-fallback || { echo "backup failed; not moving staged file" >&2; exit 1; }
     fi
     sudo mv /etc/keyd/chell.conf.staged /etc/keyd/chell.conf
   fi
   sudo systemctl restart keyd
   journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"
   ```

   任何錯誤立即還原（步驟 7）。請保持第二個 TTY/root shell
   開啟。keyd 的緊急序列（按住 `Backspace` + `Escape` + `Enter`）
   只是**緊急停止**：不會還原檔案，且服務仍啟用時
   壞設定會在下次啟動／開機時回來。

9. 停止守護程式後的裝置探索（僅在裝置 id 不清楚時）：

   ```bash
   sudo systemctl stop keyd
   sudo keyd.rvaiya monitor   # Debian/Ubuntu package
   # or: sudo keyd monitor    # source build or other distros
   # press Search and a top-row key; note the FULL printed device id
   ```

   以 Ctrl-C 結束 `monitor`，再於**另一個**區塊啟動服務
   （Ctrl-C 可能丟棄貼上區塊的其餘內容）：

   ```bash
   sudo systemctl start keyd
   ```

   僅在確有必要時才將完整 id 放入 `[ids]` — 它與
   硬體/kernel 相關。

X11 使用者可能需要在重啟 `keyd` 後重新套用 `setxkbmap`。

---

## 💡 鍵盤背光（2026-08-29 驗證）

驅動程式 `cros_kbd_led_backlight`（經 `cros_ec_lpcs` / `GOOG0002:00`）提供：

```text
/sys/class/leds/chromeos::kbd_backlight/{brightness,max_brightness,trigger}
  max_brightness=100, trigger=[none] ...
```

* **手動**：`echo 50 | sudo tee /sys/class/leds/chromeos::kbd_backlight/brightness` 或 `c640-ec-control kblight 50`
* **GNOME（Wayland）**：`busctl --user get-property org.gnome.SettingsDaemon.Power /org/gnome/SettingsDaemon/Power org.gnome.SettingsDaemon.Power.Keyboard Brightness` 與 `StepUp/StepDown/Toggle`（每步 +5，Toggle=0）。Quick Settings 滑桿會自動出現。
* **持久化**：`systemd-backlight@leds:chromeos::kbd_backlight.service` 儲存至 `/var/lib/systemd/backlight/...:leds:chromeos::kbd_backlight`
* **權限**：`ec/61-chromeos-kbd-backlight.rules`（`TAG+="uaccess"` + `GROUP plugdev MODE="0660"`）由 `./ec/install-ec.sh` 部署；若不可寫入，腳本會退回 `sudo tee`。

驗證：

```bash
ls -l /sys/class/leds/chromeos::kbd_backlight/  # should exist
cat /sys/class/leds/chromeos::kbd_backlight/max_brightness  # 100
cat /sys/class/leds/chromeos::kbd_backlight/brightness
c640-ec-control status | grep -A2 "Keyboard Backlight"
busctl --user call org.gnome.SettingsDaemon.Power /org/gnome/SettingsDaemon/Power org.gnome.SettingsDaemon.Power.Keyboard StepUp
```

## 🧪 驗證與測試

預設 `hwdb` 映射與選用的 `keyd` F1-F10 層出現在
不同的輸入裝置上，請分別驗證。

**1. 預設 `hwdb` 頂排 keycode** — 停止 `keyd`，再對
實體鍵盤使用 `evtest`：

```bash
sudo systemctl stop keyd 2>/dev/null || true
sudo evtest
# Select "AT Translated Set 2 keyboard" and press the top-row keys:
# KEY_BACK / KEY_FORWARD / KEY_REFRESH / KEY_F11 / KEY_SCALE / brightness / mute / volume.
```

這只確認預設的 ChromeOS/多媒體映射：`hwdb` 本身不
送出 F1-F10。`2>/dev/null || true` 後綴讓未安裝 `keyd` 時
的停止指令也無害。

**2. 選用的 `keyd` F1-F10** — 啟動 `keyd` 並在按住
Search/Meta 時觀察其虛擬鍵盤：

```bash
sudo systemctl start keyd
sudo evtest
# Select "keyd virtual keyboard", hold Search/Meta and press a top-row key → F1-F10.
# Alternatively:
#   keyd.rvaiya monitor   # Debian/Ubuntu package
#   keyd monitor         # source build or other distros
```

一旦 `keyd` 取得內建鍵盤，那些事件就不再出現在
`AT Translated Set 2 keyboard`。Search 在按下瞬間即為 Meta/Super，
按住期間皆然；Search+頂排無論放開順序都會產生 F1-F10（快速
和弦亦然），不送 CapsLock 也不送多媒體鍵。
