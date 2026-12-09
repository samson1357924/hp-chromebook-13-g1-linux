<!-- markdownlint-disable MD013 -->

# 鍵盤頂排映射（HP Chromebook 13 G1）

ChromeOS 裝置以專用頂排動作鍵取代傳統
F1-F12 鍵。在標準 Linux 下，這些鍵可在
kernel/硬體層以 `systemd-hwdb` 映射，或在輸入守護程式層以
`keyd` 映射。預設 `systemd-hwdb` 映射只送出 ChromeOS/多媒體動作 —
本身不送出 F1-F10；那些（以及 Search+Backspace → `Delete`）來自選用的
`keyd` 設定。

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
| **Backspace** | ⌫（Backspace） | —² | —²（未重新映射） | Backspace | `Delete` |

¹ Kernel `atkbd` 預設（`db` → `KEY_LEFTMETA`）；本 repo 的 hwdb 沒有 `db` 項目。
² Backspace 不是頂排 `hwdb` 鍵（repo 的 hwdb 沒有 Backspace 項目，
沿用 kernel 預設，且 keyd `[main]` 也沒有 Backspace 綁定）：單按
Backspace 仍為 Backspace；只有 `keyd` 的 `[meta:M]` 層在按住
Search/Meta 時將它映射為 `Delete`（見下方選項 2 的「以 Backspace
產生 Delete（向前刪除）」）。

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
單按頂排鍵則保留其多媒體/動作鍵。在同一個 Meta 層中，按住
Search/Meta 並按下 Backspace 會送出 `Delete`（向前刪除）；單按
Backspace 仍為 Backspace。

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

### 選項 2：`keyd` 守護程式（選用 — 按住 Search/Meta 取得 F1-F10 與 Delete）

`keyboard/keyd/cros.conf` 讓 **Search 鍵**在**輕觸時為 CapsLock**、
**按住時為 Super/Meta**：它是 `[main]` 中的
`overload(meta, capslock)`，搭配 `[global] overload_tap_timeout = 200`，
因此輕觸會送出 CapsLock，按住 Search 則進入同時承載下方 F1-F10
頂排映射與 Search+Backspace → `Delete` 的 Meta 層。Search
在按下瞬間即為 Meta/Super，按住期間皆然；Search+頂排會產生
上表所列的 `F1-F10`，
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

#### 以 Backspace 產生 Delete（向前刪除）

| 和弦 | 結果 | 在 `keyboard/keyd/cros.conf` 中的狀態 |
| :--- | :--- | :--- |
| 按住 Search/Meta + Backspace | `Delete`（向前刪除） | 選用 `keyd` 設定中**預設啟用**：`[meta:M]` 中的 `backspace = delete`，與 Search+頂排 → F1-F10 並列。單按 Backspace 仍為 Backspace（`[main]` 沒有 Backspace 綁定）。 |
| **左側 Alt + Backspace** | `Delete`（ChromeOS 風格的向前刪除） | **選用，預設未啟用**：取消註解兩行 `# [alt:A]` 與 `# backspace = delete`。它可與上方的 Search 綁定共存。右側 Alt／AltGr 維持不變：`[alt:A]` 只綁定 `leftalt`；`rightalt` 屬於 `altgr` 層，未啟用（啟用後設定上的 `rightalt-backspace-passthrough` fixture 固定此行為）。 |

Search 和弦之所以有效：Search 是 `overload(meta, capslock)`，搭配
`[global] overload_tap_timeout = 200` — 輕觸 Search 取得 CapsLock，
按住則進入 Meta 層（`[meta:M]`），F1-F10 映射與
`backspace = delete` 都在該層。

選用左側 Alt 區塊的取捨：在終端機中，左側 Alt+Backspace 通常是刪除
前一個字；啟用它會在內建鍵盤上全系統取代該行為（設定範圍限定為
`k:0001:0001`）。若要啟用或還原它（或將 Search 和弦加入既有安裝），
請依下方步驟 9 之後的「更新既有安裝」新小節操作 — 每次都修改暫存的
擁有者設定副本，絕不直接編輯 `/etc/keyd/` 下的生效中檔案。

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
     的排除行（例如 `-<full-internal-id>`）只有在 `include` 行**之前**出現才有效
     （keyd 會在第一個相符項返回）；不要刪除
     被 include 的檔案。若你編輯 `/etc/keyd` 以外的檔案，請自行備份：
     快照只涵蓋 `/etc/keyd`。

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
   * 沒有其他檔案明確匹配內建鍵盤（沒有 `0001` 前綴項目，也沒有
     include 提供這種項目）-> 簡單安裝（步驟 5a）。
   * 其他檔案明確匹配 `0001`、`0001:0001` 或完整 id（或被 include
     的檔案如此）-> 刻意遷移（步驟 5b）。排除行（`-<id>`）不是
     歸屬宣告：請檢視它，不要直接刪除。

5. 安裝：

   a. 簡單安裝（沒有既有 `chell.conf`，也沒有其他明確匹配）：

      ```bash
      [ ! -e /etc/keyd/chell.conf ] || { echo "chell.conf exists; use the migration path" >&2; exit 1; }
      sudo -v || { echo "sudo failed" >&2; exit 1; }

      # Supplementary preflight only: keyd monitor (step 5b(1)) and the
      # current-invocation journal (step 6) are authoritative.
      # An exclusion line (leading -) is reported for inspection, not removed.
      if matches=$(sudo grep -rnE --include='*.conf' '^[[:space:]]*-?(k:)?0001(:0001(:[0-9a-fA-F]+)?)?([[:space:]]|$)' /etc/keyd/); then
        printf '%s\n' "$matches"
        echo "another config references the internal keyboard (inspect any - exclusion); use the migration path" >&2; exit 1
      else
        status=$?
        [ "$status" -eq 1 ] || { echo "keyd config inspection failed (grep exit $status); stopping" >&2; exit 1; }
      fi

      if includes=$(sudo grep -rnE '^[[:space:]]*include[[:space:]]' /etc/keyd/); then
        printf '%s\n' "$includes"
        echo "include directives found: inspect the included files first; stopping" >&2; exit 1
      else
        status=$?
        [ "$status" -eq 1 ] || { echo "keyd config inspection failed (grep exit $status); stopping" >&2; exit 1; }
      fi

      # package binary on Debian/Ubuntu (the service is still `keyd`), else a source build
      if command -v keyd.rvaiya >/dev/null; then
        keyd.rvaiya check keyboard/keyd/cros.conf || { echo "check failed; not installing" >&2; exit 1; }
      elif command -v keyd >/dev/null; then
        keyd check keyboard/keyd/cros.conf || { echo "check failed; not installing" >&2; exit 1; }
      else
        echo "keyd not found" >&2; exit 1
      fi

      sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf || { echo "install failed; not activating" >&2; exit 1; }
      if ! sudo systemctl enable keyd || ! sudo systemctl restart keyd; then
        echo "activation failed; roll back (step 7)" >&2; exit 1
      fi
      ```

      `keyd check` 只檢查語法：無法偵測跨檔案的重複或同 rank id
      （步驟 2），因此步驟 6 的日誌檢查仍不可省略。
      兩種形式都需 keyd >= 2.6。`keyd.rvaiya` 是 Debian/Ubuntu
      的**套件**執行檔；原始碼編譯會安裝 `keyd`
      （`/usr/local/bin/keyd`），因此該處適用 `keyd check ...`。Ubuntu 26.04
      內建 keyd 2.5.0：該版本會印出用法並以 0 結束，但**不會驗證**
      任何內容 - 見步驟 8 的備援。上述 grep 防護只是輔助：
      它認得裸 id、前綴、完整 id 與排除行，並會在發現 include 指示或
      檢查錯誤時停止，但無法解析 include 或執行期 id。`keyd monitor`
      （步驟 5b(1)）與現行 invocation 的匹配行（步驟 6）才是權威。

   b. 刻意遷移（其他 keyd 設定明確匹配內建鍵盤）。
      此路徑會變更多個檔案：先暫存並驗證每一項變更，再於同一個
      時間窗內套用。啟用前的檢查失敗不會動到生效中的檔案；
      啟用後失敗則需要步驟 7 的還原。

   **1) 先確認內建裝置的完整 id**：`0001` 或 `0001:0001` 這類寬鬆 id
   也可能匹配其他裝置，因此請記錄完整的 `<vendor>:<product>:<uid>`：

   ```bash
   sudo systemctl stop keyd
   sudo keyd.rvaiya monitor   # Debian/Ubuntu package
   # or: sudo keyd monitor    # source build or other distros
   # press Search and a top-row key; record the FULL id, e.g. 0001:0001:1a2b3c4d
   ```

   以 Ctrl-C 結束 `monitor`，再於**另一個**區塊啟動服務
   （Ctrl-C 可能丟棄貼上區塊的其餘內容）：

   ```bash
   sudo systemctl start keyd
   ```

   此 id 以 `keyd monitor` 為準；步驟 5a 的 grep 防護只是輔助。

   **2) 決定歸屬，但不丟棄其他裝置**：若其他裝置可能依賴寬鬆項目
   （例如 `k:0001`），請保留它，並在該檔案的 `[ids]` 中於它**之前**
   加入**有順序的**排除行（keyd 會依序檢查 id；排除會讓該設定對
   此裝置回報不匹配）：

   ```text
   [ids]
   # internal Chell keyboard, full id from step 1
   -0001:0001:1a2b3c4d
   # kept: other 0001 devices still match
   k:0001
   ```

   keyd 不支援 `[ids]` 中的行尾註解：`#` 只有在行首才是註解。
   請使用完整 id：較短的排除行（例如 `-0001:0001`）也會排除任何具有
   該前綴的其他裝置，且 uid 是從裝置名稱/能力推導而來，因此在 kernel 或
   驅動程式更新後請重新確認完整 id。對每個可能匹配的其他檔案重複此步驟。只有在單一 id 行匹配內建
   裝置、且不可能有其他裝置依賴它時才移除該行。
   絕不刪除整個 `[ids]` 段或檔案：保留其他所有 id 與
   綁定。若 `[ids]` 來自 `include`，請編輯被 include 的檔案，或將排除行放在
   `include` 行**之前**（keyd 會在第一個相符項返回）。

   **3) 暫存每一個將變更的檔案** - 生效中的檔案保持不動：

   ```bash
   changed=(/etc/keyd/default.conf)   # every live file you will change
   : "${snap:?set snap from step 3}"   # e.g. snap=/etc/keyd.bak.XXXXXXXX
   printf '%s\n' "${changed[@]}" | sudo tee "$snap/changed.list" >/dev/null
   for f in "${changed[@]}"; do
     [ ! -e "$f.staged" ] || { echo "$f.staged exists; move it away first" >&2; exit 1; }
     sudo cp -a "$f" "$f.staged" || { echo "staging $f failed; nothing changed" >&2; exit 1; }
   done
   sudoedit /etc/keyd/default.conf.staged   # add the exclusion line here
   ```

   Chell 設定也要暫存：從既有的 `chell.conf` 開始（合併仍需要的
   repo 綁定），或從 repo 設定開始：

   ```bash
   [ ! -e /etc/keyd/chell.conf.staged ] || { echo "chell.conf.staged exists; move it away first" >&2; exit 1; }
   if [ -e /etc/keyd/chell.conf ]; then
     sudo cp -a /etc/keyd/chell.conf /etc/keyd/chell.conf.staged || { echo "staging chell.conf failed; nothing changed" >&2; exit 1; }
   else
     sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf.staged
   fi
   sudoedit /etc/keyd/chell.conf.staged   # merge the needed bindings here
   ```

   **4) 驗證每一個暫存候選檔** - 此時生效中的檔案尚未變更：

   ```bash
   : "${changed[0]:?set changed=(...) from step 5b(3)}"

   # keyd check only WARNS about an unresolved include and still exits 0:
   # verify every include target exists before validating.
   for f in "${changed[@]}" /etc/keyd/chell.conf; do
     dir=$(dirname "$f")
     while read -r inc; do
       [ -n "$inc" ] || continue
       if ! sudo test -e "$dir/$inc" \
         && ! sudo test -e "/usr/share/keyd/$inc" \
         && ! sudo test -e "/usr/local/share/keyd/$inc"; then
         echo "unresolved include '$inc' in $f.staged; stopping" >&2; exit 1
       fi
     done < <(sudo awk '$1 == "include" { print $2 }' "$f.staged")
   done

   check_keyd() {
     if command -v keyd.rvaiya >/dev/null; then keyd.rvaiya check "$1"
     elif command -v keyd >/dev/null; then keyd check "$1"
     else echo "keyd not found" >&2; return 1
     fi
   }
   for f in "${changed[@]}" /etc/keyd/chell.conf; do
     check_keyd "$f.staged" || { echo "check failed for $f.staged; nothing live changed" >&2; exit 1; }
   done
   ```

   `keyd check` 只檢查語法：無法偵測跨檔案的重複或同 rank id
   （步驟 2），因此步驟 6 仍不可省略。它也只會對無法解析的 `include`
   發出警告（exit 0），因此上方的迴圈會先確認目標存在。兩種形式都需 keyd
   >= 2.6；在 keyd < 2.6 上此關卡無法驗證任何內容 - 見步驟 8。若
   檔案使用 `include`，`keyd check` 會相對於被檢查檔案所在目錄
   解析它，因此請在暫存檔名就位的 `/etc/keyd` 暫存副本中驗證，
   或將其視為啟用後驗證。

   **5) 在同一個時間窗內套用所有暫存檔並重啟**：

   ```bash
   : "${changed[0]:?record the files you changed}"
   # fresh shell: mapfile -t changed < <(sudo cat "$snap/changed.list")
   : "${snap:?set snap from step 3}"
   printf '%s\n' "${changed[@]}" | sudo tee "$snap/changed.list" >/dev/null
   for f in "${changed[@]}" /etc/keyd/chell.conf; do
     [ -e "$f.staged" ] || continue   # e.g. chell.conf already handled via changed
     sudo mv "$f.staged" "$f" || { echo "apply failed at $f; roll back (step 7)" >&2; exit 1; }
   done
   if ! sudo systemctl enable keyd || ! sudo systemctl restart keyd; then
     echo "activation failed; roll back (step 7)" >&2; exit 1
   fi
   ```

   **6) 驗證並在任何失敗時還原**：執行步驟 6。若重啟錯誤、
   解析錯誤或匹配行不正確，立即從快照還原每個曾變更的檔案
   （步驟 7），重啟後再次驗證。步驟 7 會還原 `chell.conf`
   與 `changed` 中位於 `/etc/keyd` 下的每個檔案；在 `/etc/keyd`
   之外的檔案會被略過，請在編輯前自行備份。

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
      [ -d "$snap" ] && sudo test -e "$snap/.complete" || { echo "snapshot missing or incomplete: $snap; restore the live files from your own backup by hand" >&2; exit 1; }

      # The changed array does not survive a fresh shell or reboot: recover
      # the list persisted during staging.
      if sudo test -e "$snap/changed.list"; then
        mapfile -t changed < <(sudo cat "$snap/changed.list")
      else
        echo "WARNING: $snap/changed.list is missing: files you changed may NOT be restored; inspect /etc/keyd by hand" >&2
      fi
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
            echo "SKIP $f: outside the snapshot; restore it from your own backup" >&2
            ;;
        esac
      done
      for f in "${restore_files[@]}"; do
        sudo rm -f "$f.staged"   # staged copies were never active
      done
      ```

      若沒有可用的快照（例如程序結束後被刪除），
      **不要刪除任何東西**：沒有快照就無法得知原始內容。
      請從自己的備份還原生效中的檔案，或手動重建編輯過的 `[ids]` 行，
      再手動恢復服務狀態。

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

   c. 不要刪除較舊的快照。`sudo rsync -a --delete --exclude='/.complete' --exclude='/changed.list' "${snap:?set snapshot path}/" /etc/keyd/` 僅作為最後手段提供精確狀態：它會刪除快照後建立的檔案，請先確認（並非必要）。見 [docs/zh-TW/UNINSTALL.md](../docs/zh-TW/UNINSTALL.md) 的還原章節。

8. keyd < 2.6 備援（`check` 不會驗證）：在 keyd 2.5 上 `check`
   會印出用法並以 0 結束，因此步驟 5 的啟用前關卡無法
   保護你。這是**不可避免的啟用後備援**：與 keyd >= 2.6 不同，
   設定在你能得知它是否可解析之前就已生效。請套用
   每個暫存檔、重啟，並立即檢查現行 invocation；
   任何錯誤都還原（步驟 7）：

   ```bash
   # staged files are never read by keyd: move every candidate into place first
   # (in a fresh shell, set changed=(...) as in step 5b)
   for f in ${changed[@]+"${changed[@]}"} /etc/keyd/chell.conf; do
     [ -e "$f.staged" ] || continue
     sudo mv "$f.staged" "$f"
   done
   sudo systemctl restart keyd || { echo "activation failed; roll back (step 7)" >&2; exit 1; }
   journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"
   ```

   任何錯誤立即還原（步驟 7）。請保持第二個 TTY/root shell
   開啟。keyd 的緊急序列（按住 `Backspace` + `Escape` + `Enter`）
   只是**緊急停止**：不會還原檔案，且服務仍啟用時
   壞設定會在下次啟動／開機時回來。

9. 停止守護程式後的裝置探索：遷移路徑會先執行此步驟
   （步驟 5b(1)）- 它會停止 `keyd`、執行 `keyd monitor`，再啟動服務。
   僅在確有必要時才將它印出的完整 id 放入 `[ids]` - 它與
   硬體/kernel 相關。

X11 使用者可能需要在重啟 `keyd` 後重新套用 `setxkbmap`。

#### 更新既有安裝 — 將 Search+Backspace → `Delete` 與選用左側 Alt 區塊套用至既有安裝

使用本小節，將 Search+Backspace → `Delete` 加入該綁定存在之前就已
安裝的系統、啟用或還原選用左側 Alt 區塊，或兩者皆做。既有安裝**不會**
自動取得新綁定。不要直接編輯 `/etc/keyd/` 下的任何生效中檔案，也不要
將 repo 的 `cros.conf` 複製覆寫至既有或已客製化的設定：保留擁有者檔案
中的本機綁定。

* 先執行步驟 0–4：記錄先前的服務狀態（步驟 1）、檢查歸屬與 include
  以及唯一擁有者問題（步驟 2），並建立**新的**唯一快照（步驟 3；
  安裝當時的快照涵蓋不了今天的檔案）。
* 以步驟 6 的方法，確認現行 invocation 對 `0001:0001` 實際匹配的
  唯一擁有者設定；只將該擁有者檔案暫存為 `<file>.staged`（步驟
  5b(3)）。絕不新增第二個明確的裝置匹配或第二個宣稱同一裝置的檔案。
* 僅在暫存副本中操作：若缺少 Search 和弦，在 `[meta:M]` 加入
  `backspace = delete`；及／或取消註解恰好兩行 `# [alt:A]` 與
  `# backspace = delete` 以啟用左側 Alt 選項（右側 Alt／AltGr 維持
  不變）。
* 以版本相符的執行檔驗證暫存候選檔：Debian/Ubuntu 用
  `keyd.rvaiya check`、原始碼編譯用 `keyd check`，僅限 keyd >= 2.6。
  在 keyd < 2.6（例如 Ubuntu 26.04／2.5.0，`check` 會以 0 結束卻
  不驗證任何內容）時，改用步驟 8 的啟用後備援，手邊備妥新快照並
  開啟第二個 TTY／root shell。
* 啟用暫存檔案（步驟 5b(5)／步驟 8），驗證**現行** invocation 仍
  匹配同一擁有者檔案（步驟 6），並測試 Search+Backspace、左側
  Alt+Backspace（若已啟用）與單按 Backspace。任何錯誤都還原（步驟 7）。
* 若要還原，以相同流程處理暫存副本：將左側 Alt 兩行重新註解，及／或
  移除 `[meta:M]` 的 `backspace = delete` 行以停用 Search Delete；
  驗證、啟用、重新驗證，任何錯誤都還原（步驟 7）。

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

預設 `hwdb` 映射與選用的 `keyd` F1-F10/Delete 層出現在
不同的輸入裝置上，請分別驗證。Delete 和弦同時由靜態
設定測試（`bash tests/keyboard-keyd-test.sh`，230 項檢查；
Delete 另外經靜態測試）與 keyd `test-io` 行為測試 fixture 涵蓋。
在預設設定下，`tests/keyd/` 套件於 keyd v2.6.0 通過 20 項
（CI／本機），包括 `search-backspace-delete`、
`search-backspace-delete-fast`、
`search-backspace-delete-search-released-first`、
`search-backspace-delete-no-stuck-modifier`、`backspace-alone`
與 `alt-backspace-passthrough`。最後一項只證明預設未啟用：
在預設設定下，左側 Alt+Backspace 直接穿透、沒有 `Delete`。
啟用後的左側 Alt 區塊在暫時取消註解的設定上另行測試，由
`tests/keyd-alt-enabled/` 的 5 項 suite 涵蓋
（`alt-backspace-delete`、`alt-shortcut-passthrough`、
`alt-backspace-delete-no-stuck`、
`alt-backspace-delete-alt-released-first`、
`rightalt-backspace-passthrough`）— 單獨報告，絕不併入預設的
20 項 — 並加上在該啟用設定上重跑的 2 項共存測試
（`search-backspace-delete`、`backspace-alone`）。同一套擴充
矩陣亦已於 2026-12-09 在本機以 keyd v2.5.0 harness 驗證
（兩套 suite 皆然）；CI 僅執行 v2.6.0。test-io 依上述方式，
涵蓋 F1-F10 層與 Delete 和弦；不主張 Delete 經 `evtest`
擷取、實體按鍵或即時 daemon 驗證。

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

**2. 選用的 `keyd` F1-F10/Delete** — 啟動 `keyd` 並在按住
Search/Meta 時觀察其虛擬鍵盤（下方的 `evtest` 程序是觀察
F1-F10 頂排層；依上述說明，test-io 涵蓋預設設定的 F1-F10 層
與 Delete 和弦（20 項），並在暫時取消註解的設定上另行涵蓋已
啟用的左側 Alt 區塊（5 項 suite，另加 2 項共存重跑），Delete
另外經靜態測試 — 不主張 Delete 經 `evtest` 擷取、實體按鍵或
即時 daemon 驗證）：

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
