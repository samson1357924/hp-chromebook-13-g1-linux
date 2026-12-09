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
     （唯一的例外是下方「更新既有安裝」小節，且僅當 `chell.conf` 是被確認的
     唯一擁有者、且更新是在暫存副本中進行時。）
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
   下方「更新既有安裝」小節會以 `$owner` 參數化此預期的相符檔案；
   上方範例是 `chell.conf` 為擁有者的情況。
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

#### 更新既有安裝 — Search+Backspace → `Delete` 與選用的左側 Alt 區塊

使用本小節，將 Search+Backspace → `Delete` 加入該綁定存在之前就已建立的安裝、
啟用或還原選用的左側 Alt 區塊，或兩者皆做。既有安裝**不會**自動取得新綁定。
不要直接編輯 `/etc/keyd/` 下的任何生效中檔案，也不要將 repo 的 `cros.conf`
複製覆寫既有或已客製化的設定：保留本機綁定於擁有者設定中。
本小節是自包含且僅限擁有者的流程：它只會暫存、驗證、啟用、驗證現行 invocation，
並（出錯時）還原**唯一**的擁有者檔案。它絕不會建立第二個 `chell.conf`，
絕不會為了簡單更新而新增排除行，也絕不會在更新時執行步驟 5b(5) 或步驟 8 的
啟用迴圈（這兩個迴圈也會一併提升過期的 `chell.conf.staged`）。

* **步驟 4 決策關卡的更新例外，以及先執行步驟 0-3。** 先執行步驟
  0-3（不是「0-4」）：記錄先前的服務狀態（步驟 1）、檢查歸屬、include
  以及唯一擁有者問題（步驟 2），並建立**新的**唯一快照（步驟 3；
  安裝當時的快照涵蓋不了今天的檔案）。步驟 4 決策關卡仍適用於安裝、覆寫或
  建立 `chell.conf`。唯一的例外是本小節，且僅限下方被確認的唯一擁有者的
  暫存就地更新：絕不用步驟 5a 的安裝區塊來更新，也絕不為了簡單更新而
  建立 `chell.conf` 或新增排除行。
* **唯一擁有者。** 確認擁有內建鍵盤 `0001:0001` 的那一份檔案。若 `was_active`
  為 `active`，使用即時證據（步驟 6 的方法）：現行 invocation 中針對內建鍵盤的
  `match` 行必須恰好有一行指名 `$owner`。此類行有零行或多行，或相符行指名
  `/etc/keyd/` 以外的檔案，都表示此處沒有唯一擁有者。若 `was_active` 為
  `inactive`，使用靜態證據（步驟 2）：`/etc/keyd/` 中恰好有一份檔案以正面明確
  方式宣稱內建鍵盤（`0001:0001`、`k:0001:0001` 或完整 id 項目，或提供此種項目的
  `include`——但見下方 include 規則）；稱它為「靜態擁有者，即時結果未驗證」。
  其他任何檔案都不得是同等優先權的競爭者：另一份檔案若對同一裝置有正面明確項目，
  即為競爭者，因此就本小節而言停止，改用步驟 5b 遷移。只有萬用字元的
  其他檔案與只有排除行的情況**不是**競爭者：檢查它們、讓它們保留原位，
  兩者都不刪除。
* **`chell.conf` 的情況。** 若 `chell.conf` 是 `$owner`，繼續套用本小節
  （僅限暫存副本）。若 `chell.conf` 存在但不是 `$owner`，停止：使用刻意的裝置
  範圍遷移（步驟 5b(1)-(2)，然後步驟 5b 的其餘部分）。若 `chell.conf`
  不存在而另一份檔案是 `$owner`，僅在下方範圍檢查通過時才繼續；不要為了
  此更新建立 `chell.conf`（或排除行）。若完全沒有擁有者，本小節不適用：
  回到步驟 4（步驟 5a 全新安裝，或步驟 5b 遷移）。
* **範圍前置條件（僅限擁有者檢查）。** 將 `owner` 設為暫定的唯一擁有者，
  然後印出它的 `[ids]` 段與 `include` 行：

  ```bash
  owner=/etc/keyd/default.conf   # EDIT: tentative owner; quote if spaces
  sudo awk '/^[[:space:]]*\[ids\][[:space:]]*$/{n=1; print; next} /^[[:space:]]*\[/{n=0} n' "$owner"
  sudo grep -n '^[[:space:]]*include[[:space:]]' "$owner" || true
  ```

  以下方 include 規則判斷印出的 `[ids]` 段（註解行與空白行不是項目）。
  **只有**在至少有一個正面項目、且**每個**正面項目都恰好是 `0001:0001`、
  `k:0001:0001` 或完整內建 id `0001:0001:<uid>`（`<vendor>:<product>:<uid>`
  形式，同理亦可為 `k:` 前綴）時才**通過**。排除行（`-<id>`）可以存在：
  檢查它們，不要刪除它們；它們既不是正面項目，也不是競爭者。在下列情況
  就本小節而言**停止**，改用步驟 5b 範圍遷移：`*` 項目、僅 vendor 的項目
  （例如 `0001` 或 `k:0001`）、任何其他 vendor:product 或完整 id、任何無法辨識
  的正面項目、沒有 `[ids]` 段，或沒有正面項目。repo 形式 `k:0001:0001`
  在此已足夠限定範圍而能通過：它仍可能匹配任何其他宣稱 `0001:0001`
  的 AT 鍵盤（PS/2、uinput 等）——上方選項 2 已重述此殘餘注意事項，而它**不是**
  就地更新的停止理由。
* **Include 規則。** 對於上方印出的每一行 `include`，若有任何被 include 的檔案
  提供 `[ids]` 段或要編輯的段（`[main]`、任何 meta 同等層——無後綴的
  `[meta]` 標頭或任何有後綴的 `[meta...]` 標頭——或任何 alt 同等層——
  無後綴的 `[alt]` 標頭或任何有後綴的 `[alt...]` 標頭），或 include
  無法解析，就本小節而言停止（改用步驟 5b 遷移／刻意處理）。
  無關但可解析的 include 可以保留：例如只提供 `[global]` 且你不編輯的被 include
  檔案——在相同目錄暫存可保留其解析結果，且在 >= 2.6 路徑上，下方驗證區塊
  會檢查每個目標是否存在（< 2.6 路徑由上方的散文檢查把關，再加上下方啟用後
  日誌檢查與還原）。`/etc/keyd/` 之外的擁有者，或擁有者為 symlink，同樣是
  就本小節而言的停止（下方設定區塊會防護兩者）：此處的快照與還原都不涵蓋此種檔案。
* **服務狀態保留——絕不在此 enable。** 此更新絕不會執行 `systemctl enable`。
  僅在 `was_active` 為 `active` 時才重啟。四種已記錄情況為：

  * `enabled` + `active`：在啟用區塊中重啟；結束時為 `enabled` + `active`；
    立即驗證（下方驗證區塊）——於驗證時判斷，而非僅憑已記錄的值：
    若屆時 `keyd` 不再是 active，驗證區塊會失敗，你應還原。
  * `enabled` + `inactive`：僅進行已檢查的移動，不要啟動；結束時為
    `enabled` + `inactive`；啟用時**未驗證**——驗證延至下次啟動，
    屆時由驗證區塊判斷當時的狀態（見下方）。
  * `disabled` + `active`：僅重啟，絕不 enable；結束時為
    `disabled` + `active`；立即驗證（下方驗證區塊）——於驗證時判斷，
    而非僅憑已記錄的值：若屆時 `keyd` 不再是 active，驗證區塊會失敗，
    你應還原。
  * `disabled` + `inactive`：僅進行已檢查的移動，不要啟動也不要 enable；
    結束時為 `disabled` + `inactive`；啟用時**未驗證**——驗證延至
    下次啟動，屆時由驗證區塊判斷當時的狀態（見下方）。

  其他任何 `was_enabled`/`was_active` 值（`masked`、`static`、`failed`、
  空值等）都是未預期的：在暫存或啟用前停止，先重新記錄狀態（步驟 1）。
  已記錄的 `was_enabled`/`was_active` 值是不可變更的歷史還原狀態：
  絕不要覆寫它們來讓後續檢查通過；驗證區塊會另外讀取目前狀態
  （`now_active`），不需要把 `was_active` 改為 `active` 來強行驗證——
  那會破壞還原狀態。延後驗證情況的誠實說明：服務為 inactive 時，
  檔案已套用，但啟用時**未驗證**。下次啟動後重新執行驗證區塊：
  它判斷當時的目前狀態。若屆時 `keyd` 為 active，不論
  `was_active` 為何，它都會驗證現行 invocation；若仍 inactive
  （只有仍 inactive 才延後），exit 0 只是再次延後、**不是**通過——
  還不要測試和弦，之後啟動時再重新執行該區塊；若 `was_active`
  為 `active` 但目前 `keyd` 為 inactive，區塊會失敗，你應還原；
  若目前狀態為 `failed` 或任何其他未預期狀態，區塊同樣會失敗
  （不是延後）——只有在通過後才測試和弦；下次啟動後的第一次檢查
  是下方驗證區塊，然後才是和弦。在 keyd < 2.6 上，inactive 服務
  若不啟動也無法在啟用後測試，因此下方備援區塊會在該情況下於
  移動前停止：改用 >= 2.6 執行檔驗證候選檔並走 >= 2.6 路徑，
  或另行手動作出刻意的暫時啟動決定；絕不要留下未驗證的設定，
  在下次啟動／開機時載入。
* **全新 shell：先執行還原區塊。** 在拍攝快照並執行下方設定區塊的同一個 shell 中，
  略過此區塊。在新 shell 中，先執行此區塊，並重新輸入 EDIT 值（步驟 3 印出的
  快照路徑，以及步驟 1 記錄的 `was_enabled`/`was_active` 值）。若路徑含有空格，
  請將指派加上引號。

  ```bash
  snap=/etc/keyd.bak.XXXXXXXX   # EDIT: the new snapshot path printed in step 3
  if ! [ -d "$snap" ] || ! sudo test -e "$snap/changed.list"; then
    echo "changed.list missing in $snap; STOP" >&2; exit 1
  fi
  mapfile -t changed < <(sudo cat "$snap/changed.list")
  [ "${#changed[@]}" -eq 1 ] \
    || { echo "changed.list must contain exactly one line (the owner); STOP" >&2; exit 1; }
  owner="${changed[0]}"
  candidate="$owner.staged"
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner from changed.list is outside /etc/keyd; STOP" >&2; exit 1 ;;
  esac
  # was_enabled/was_active are not persisted: re-enter the step 1 values, e.g.
  # was_enabled=enabled; was_active=active   (EDIT to the recorded values)
  : "${was_enabled:?re-enter was_enabled from step 1}"
  : "${was_active:?re-enter was_active from step 1}"
  ```

* **只暫存擁有者。** 將 `owner` 設為上方確認的唯一擁有者（與範圍檢查相同的值；
  若路徑含有空格，請將指派加上引號），重用步驟 3 的 `snap` 以及步驟 1 記錄的
  `was_enabled`/`was_active`（不要現在重新記錄）。任何預先存在的 `*.staged`
  檔案——包括過期的 `chell.conf.staged`——都會在暫存任何內容前停止此區塊；
  請自行檢查它並將它移走（此處不會刪除或提升它）。精確的目標清單會以唯一一行
  形式存入新快照的 `changed.list`，因此全新 shell 可以用上方還原區塊取回它。

  ```bash
  owner=/etc/keyd/default.conf   # EDIT: the one file the current invocation matched for 0001:0001 (step 6)
  candidate="$owner.staged"
  changed=( "$owner" )
  snap=/etc/keyd.bak.XXXXXXXX   # EDIT: reuse the new snapshot path from step 3 (same shell)
  # Reuse was_enabled/was_active recorded in step 1; do NOT re-record them now.
  : "${was_enabled:?record it in step 1}"
  : "${was_active:?record it in step 1}"
  case "$was_enabled" in
    enabled|disabled) ;;
    *) echo "unexpected was_enabled '$was_enabled'; STOP" >&2; exit 1 ;;
  esac
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner is outside /etc/keyd: the snapshot and rollback below do not cover it; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    */../*|*/..|*.staged) echo "owner $owner is not a plain live config path; STOP" >&2; exit 1 ;;
  esac
  [ ! -L "$owner" ] || { echo "owner $owner is a symlink; STOP: the snapshot and rollback do not cover its target" >&2; exit 1; }
  if ! [ -d "$snap" ] || ! sudo test -e "$snap/.complete"; then
    echo "new snapshot missing or incomplete: $snap; STOP (step 3)" >&2; exit 1
  fi
  # Reject every pre-existing staged file BEFORE creating ours: any *.staged
  # file present now is stale or another attempt (incl. chell.conf.staged).
  # Inspect it and move it away yourself; nothing here deletes or promotes it.
  for s in /etc/keyd/*.staged; do
    [ -e "$s" ] || continue
    echo "stale staged file present: $s; inspect/move it away first; STOP" >&2; exit 1
  done
  for s in "$(dirname "$candidate")"/*.staged; do
    [ -e "$s" ] || continue
    echo "stale staged file present: $s; inspect/move it away first; STOP" >&2; exit 1
  done
  [ -e "$owner" ] || { echo "owner missing: $owner; STOP" >&2; exit 1; }
  [ ! -e "$candidate" ] || { echo "$candidate exists; move it away first; STOP" >&2; exit 1; }
  # Persist the exact target list: one element, one line, so a fresh shell
  # can recover it via the recovery block above (changed.list: sole line).
  printf '%s\n' "${changed[@]}" | sudo tee "$snap/changed.list" >/dev/null \
    || { echo "could not persist $snap/changed.list; STOP" >&2; exit 1; }
  sudo cp -a "$owner" "$candidate" || { echo "staging $owner failed; nothing live changed" >&2; exit 1; }
  # Stage only: do not edit yet. Inspect "$candidate" with the next
  # block first, then edit the staged copy by the branch it shows.
  ```

* **編輯前先檢查暫存副本。** 只在 `$candidate`（上方暫存副本，絕不是生效中的
  `$owner`）上執行下一個區塊。`|| true` 後綴是刻意的：grep 沒有相符項
  正是配對缺失分支的正面證據，而且它不能中斷 root shell。一起讀取輸出的
  結果，但保持兩者的工作分開：第一個 grep 只是探索用途——它列出相關段落
  標頭與每一行 `backspace =`，包括註解行，因此註解掉的範本配對可在那裡
  被探索發現，且其 `#` 可見；註解行不起作用（註解標頭不屬於任何作用中
  段落，註解綁定絕不算作作用中綁定，註解行不是綁定）。作用中歸屬 awk
  只追蹤作用中標頭與作用中 `backspace` 綁定（略過註解行），且只對有效的
  作用中段落歸屬與作用中綁定計數具有權威性。`[alt` grep 列出作用中的
  `[alt...` 標頭（其中的 `[altgr:...]` 行是 AltGr，不是 `[alt:...]` 段）。
  依標頭在任何 `:` 之前的確切名稱（`alt`、`meta`、`altgr` 分別計算）數
  作用中的標頭：無後綴的 `[alt]`、`[meta]` 或 `[altgr]` 與其有後綴的形式
  是同一層，因為 keyd 以 `:` 之前的名稱識別層——所以同一層後出現的
  `backspace =` 行會默默覆寫先前的行。`[alt` grep 也會抓到 `altgr` 與任何
  自訂的 `alt*` 名稱，因此要看完整標頭文字，不要只信任此前綴；同樣地，
  `[meta`／`[altgr` grep 也應以完整標頭判斷。註解掉的標頭不起作用，絕不
  算作已存在的層。

  ```bash
  sudo grep -nE '^[[:space:]]*#?[[:space:]]*\[(alt[^]]*|meta[^]]*|global)\]|^[[:space:]]*#?[[:space:]]*backspace[[:space:]]*=' "$candidate" || true
  sudo awk '/^[[:space:]]*#/ {next} /^[[:space:]]*\[/ {sec=$0} /^[[:space:]]*backspace[[:space:]]*=/ {print FNR ": " sec " => " $0}' "$candidate" || true
  sudo grep -nE '^[[:space:]]*\[alt' "$candidate" || true
  sudo grep -nE '^[[:space:]]*\[(meta|altgr)' "$candidate" || true
  ```

* **只編輯暫存副本，並依分支處理：** 執行 `sudoedit "$candidate"`。
  僅在本次更新要加入 Search+Backspace 時才套用下方 Search Delete 項目
  （並遵循其中的形狀／停止情況）；僅在本次更新要啟用左側 Alt 時才套用下方
  恰好一個左側 Alt 分支——符合暫存形狀的那一個（若同時符合多個，遵循那些項目
  中的停止／交叉參照）。若你沒有啟用左側 Alt，就不要做任何 Alt 編輯
  （Alt 的停止分支不適用，但 Search／meta 與範圍／include 關卡仍然適用）。
  若你是要還原左側 Alt 而非啟用它，不要使用正向分支——改用下方 opt-in 還原
  分支（還原項目）。不要將 repo 的 `cros.conf` 複製覆寫至該暫存檔。
  在以下內容中，**alt 同等標頭**是作用中（未註解）且在任何 `:` 之前的
  名稱恰好為 `alt` 的標頭——無後綴的 `[alt]` 或任何有後綴的形式；
  **meta 同等**與 **altgr 同等**同理（名稱分別為 `meta`／`altgr`）。
  **恰好形式標頭**是完整標頭 `[alt]` 或 `[alt:A]`（meta 方面為 `[meta]`
  或 `[meta:M]`；AltGr 方面為 `[altgr]` 或 `[altgr:G]`），其周圍只允許
  空白。註解掉的標頭絕不算作已存在的層。以順序套用下方左側 Alt 子分支；
  第一個符合者為準。

  * **Search Delete（meta 同等）：** 若至少有兩個作用中的 meta 同等標頭，
    或有單一作用中的 meta 同等標頭但不是恰好形式，由於需要有意合併而
    停止。若恰好有一個 meta 同等標頭且為恰好形式（`[meta]` 或
    `[meta:M]`）：若有超過一行的作用中 `backspace` 綁定，由於需要
    有意合併而停止——keyd 取最後一行綁定，因此不做任何事或新增一行
    都不符合意圖。若它沒有作用中 `backspace` 綁定（上方作用中歸屬 awk；
    註解行不是綁定），在該段內
    其最後一個綁定之後恰好加入 `backspace = delete`——無後綴的 `[meta]`
    維持無後綴，不新增標頭。若它的作用中綁定是
    `backspace = delete`，則 Search Delete 不做任何事。若它的作用中綁定是
    其他值，由於需要有意合併而停止——不要默默覆寫它。
    若完全沒有作用中的 meta 同等段，由於需要刻意決定置放位置而停止——
    不要在此分支建立 meta 段。
  * **Alt 綁定在被 include 的檔案中：** 若擁有者 include 另一個檔案而 Alt 綁定
    位在其中，由於需要有意合併而停止——不要在此僅限擁有者的分支下默默編輯
    那第二個檔案（與上方 include 規則一致）。
  * **停止——多個／含糊的 Alt：** 若作用中的 alt 同等標頭至少有兩個
    （任何形式；無後綴的 `[alt]` 加上有後綴的一個也算多個），或有單一
    作用中的 alt 同等標頭但不是恰好形式（例如 `[alt:B]`、`[alt:AB]`
    或 `[alt:A-C]`），或外觀似 alt 但大小寫不同的標頭（例如 `[Alt]`）
    帶有作用中 `backspace` 綁定，由於需要有意合併而停止。keyd 會合併同一層的
    重複標頭，且後出現的 `backspace` 綁定依位置勝出，因此哪一段會
    生效須由操作者決定：不要選一段，也不要新增或取消註解另一個 Alt
    段來覆寫已存在的段。
  * **已存在單一 Alt 層：** 若恰好有一個作用中的 alt 同等標頭且為
    恰好形式（無後綴的 `[alt]` 或 `[alt:A]`），此分支優先於下方的配對
    分支，即使同時存在註解掉的配對或片段（那些註解行保持不動）。若該段
    有超過一行的作用中 `backspace` 綁定，由於需要有意合併而停止——
    keyd 取最後一行綁定，因此不做任何事或新增一行都不符合意圖。
    若該段沒有作用中 `backspace` 綁定（上方作用中歸屬 awk；註解行不是綁定），
    只在該段內部、段落末尾加入 `backspace = delete`，不要新增第二個標頭——
    無後綴的 `[alt]` 維持無後綴——並保留所有其他綁定。若它的作用中綁定是
    `backspace = delete`，不做任何事。若它的作用中綁定是
    `backspace = <other>`，由於需要有意合併而停止——不要在此更新中覆寫該綁定。
  * **配對存在：** alt 同等標頭計數為 0，且連續的註解行 `# [alt:A]`
    緊接著 `# backspace = delete`（由第一個 grep 顯示，並附行號且 `#`
    可見；作用中歸屬 awk 不會列出註解行）：取消恰好這兩行的註解。altgr 同等段
    （無後綴的 `[altgr]` 或 `[altgr:G]`，任何數量）不會阻擋此分支：
    逐字保留它。右側 Alt／AltGr 維持不變。
  * **部分／漂移的配對：** alt 同等標頭計數為 0，且存在可辨認的配對
    片段（只有標頭或只有綁定被註解，或配對不相鄰或間距已漂移，例如
    `#backspace=delete`）：只正規化已註解（`#`）片段行。若正規化會刪除、
    移動、取消註解或重新分段任何作用中行，則改為由於需要有意合併而停止；
    或若作用中歸屬 awk 印出段落為空的作用中 `backspace` 綁定
    （`:  =>`，位在第一個作用中標頭之前——無法確定其所屬層，且 keyd
    會拒絕這種檔案）；或若有作用中 `backspace` 綁定跟在已註解的
    `# [alt:A]` 片段之後、且其間沒有作用中標頭（awk 可能將它歸屬到
    先前的 `[main]` 或 `[meta:M]`，但它究竟是片段還是該段的綁定，須由
    操作者決定），則由於需要有意合併而停止。其他段落中未被觸及的作用中
    綁定（例如，在註解標頭片段上方的 `[meta:M]` Search 綁定）不是片段，
    不會阻擋正規化。將暫存副本正規化為恰好 `[alt:A]` 後接
    `backspace = delete`——相鄰、`=` 兩側各一個空格、位在 meta 同等段
    之後與 `[global]` 之前屬於自己的段落內（若沒有 `[global]`，緊接在
    最後一個 meta 同等綁定之後；若沒有 meta 同等段，緊接在 `[global]`
    之前；若兩個錨點都不存在，由於需要刻意決定置放位置而停止）——
    並移除任何殘留的孤行重複行，使恰好只剩一個配對。（若 alt 同等標頭
    計數至少為 1，上方已存在層分支或停止分支已決定此形狀。）
  * **配對缺失（包括只有 AltGr）：** alt 同等標頭計數為 0，且沒有配對
    片段（pre-PR 形狀）：恰好插入 `[alt:A]` 然後 `backspace = delete`
    作為新段，緊接在最後一個 meta 同等綁定之後、`[global]` 之前
    （鏡像出貨版版面；若沒有 `[global]`，在那個最後一個 meta 同等綁定
    之後；若沒有 meta 同等段，緊接在 `[global]` 之前；若兩個錨點都不
    存在，由於需要刻意決定置放位置而停止）。單獨的 altgr 同等段
    （無後綴的 `[altgr]` 或 `[altgr:G]`）不是 alt 同等段：逐字保留它，
    絕不要在其中加入左側 Alt 綁定。絕不要為了左側 Alt 而在 meta 同等段
    內單獨加入裸的 `backspace = delete`——那會變成第二個 Search 和弦。
* **keyd >= 2.6：只驗證候選檔。** `keyd check` 只檢查語法，無法偵測重複或
  同等優先權的 id（步驟 2），因此下方驗證區塊仍不可省略。候選檔中的每個
  include 目標會先檢查是否存在（相對於候選檔所在目錄，或 share 目錄）；
  上方 include 內容關卡仍適用。僅在本區塊通過後才啟用。在全新 shell 中，
  先執行還原區塊。

  ```bash
  # keyd >= 2.6 only. Fresh shell: run the recovery block first.
  : "${owner:?set owner in setup}"
  candidate="$owner.staged"
  [ -e "$candidate" ] || { echo "candidate missing: $candidate; STOP" >&2; exit 1; }
  dir=$(dirname "$candidate")
  while read -r inc; do
    [ -n "$inc" ] || continue
    case "$inc" in
      /*) sudo test -e "$inc" || { echo "unresolved include '$inc' in $candidate; STOP" >&2; exit 1; } ;;
      *) if ! sudo test -e "$dir/$inc" \
          && ! sudo test -e "/usr/share/keyd/$inc" \
          && ! sudo test -e "/usr/local/share/keyd/$inc"; then
           echo "unresolved include '$inc' in $candidate; STOP" >&2; exit 1
         fi ;;
    esac
  done < <(sudo awk '$1 == "include" { print $2 }' "$candidate")
  check_keyd() {
    if command -v keyd.rvaiya >/dev/null; then keyd.rvaiya check "$1"
    elif command -v keyd >/dev/null; then keyd check "$1"
    else echo "keyd not found" >&2; return 1
    fi
  }
  check_keyd "$candidate" || { echo "check failed for $candidate; nothing live changed" >&2; exit 1; }
  ```

* **keyd >= 2.6：只啟用候選檔。** 僅將 `$candidate` 以一次已檢查的移動
  移到 `$owner` 上，且僅在 `was_active` 為 `active` 時重啟（絕不 enable）。
  若自設定以來出現任何其他 `*.staged` 檔案，此區塊會在移動前停止。
  任何失敗都以下方僅限擁有者的還原處理。在全新 shell 中，先執行還原區塊。

  ```bash
  # keyd >= 2.6 only, after the validate block. Fresh shell: recovery first.
  : "${owner:?set owner in setup}"
  : "${was_enabled:?record it in step 1}"
  : "${was_active:?record it in step 1}"
  case "$was_enabled" in
    enabled|disabled) ;;
    *) echo "unexpected was_enabled '$was_enabled'; STOP" >&2; exit 1 ;;
  esac
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner is outside /etc/keyd; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    */../*|*/..|*.staged) echo "owner $owner is not a plain live config path; STOP" >&2; exit 1 ;;
  esac
  [ ! -L "$owner" ] || { echo "owner $owner is a symlink; STOP" >&2; exit 1; }
  now_active=$(systemctl is-active keyd 2>/dev/null || true)
  [ "$now_active" = "$was_active" ] || { echo "was_active is stale (now: $now_active); STOP, re-record step 1 before activating" >&2; exit 1; }
  candidate="$owner.staged"
  [ -e "$candidate" ] || { echo "candidate missing: $candidate; STOP" >&2; exit 1; }
  found=()
  for d in /etc/keyd "$(dirname "$candidate")"; do
    for s in "$d"/*.staged; do
      [ -e "$s" ] || continue
      dup=
      for f in ${found[@]+"${found[@]}"}; do
        [ "$f" = "$s" ] && dup=1
      done
      [ -n "$dup" ] || found+=( "$s" )
    done
  done
  if [ "${#found[@]}" -ne 1 ] || [ "${found[0]}" != "$candidate" ]; then
    echo "staged files are not exactly $candidate; inspect every *.staged file; STOP" >&2; exit 1
  fi
  sudo mv "$candidate" "$owner" || { echo "activation move failed; roll back (owner-only rollback below)" >&2; exit 1; }
  if [ "$was_active" = active ]; then
    sudo systemctl restart keyd || { echo "restart failed; roll back (owner-only rollback below)" >&2; exit 1; }
  else
    echo "was_active is inactive: keyd not started or enabled here; file applied but NOT verified (see verify block)"
  fi
  ```

* **keyd < 2.6：備援（無啟用前檢查）。** 在 keyd < 2.6（例如 Ubuntu 26.04 /
  2.5.0，其中 `check` 會印出用法並以 0 結束，卻不驗證任何內容）上，
  設定在你能得知它是否可解析之前就已生效：與 keyd >= 2.6 不同，這是
  **不可避免的啟用後備援**。請保持第二個 TTY／root shell 開啟，並備妥新快照。
  若 `was_active` 不是 `active`，下方區塊會在移動前停止（見上方服務狀態保留
  項目）。在 active 的情況裡，有一次已檢查的移動、一次重啟，以及目前 invocation
  的輸出傾印：檢查該傾印，任何錯誤都立即停止，並以下方僅限擁有者的還原處理；
  若傾印無誤，下一步執行驗證區塊。在全新 shell 中，先執行還原區塊。

  ```bash
  # keyd < 2.6 fallback only. Fresh shell: recovery first. Keep a second TTY open.
  : "${owner:?set owner in setup}"
  : "${was_enabled:?record it in step 1}"
  : "${was_active:?record it in step 1}"
  case "$was_enabled" in
    enabled|disabled) ;;
    *) echo "unexpected was_enabled '$was_enabled'; STOP" >&2; exit 1 ;;
  esac
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP" >&2; exit 1 ;;
  esac
  if [ "$was_active" != active ]; then
    echo "keyd < 2.6 with was_active=$was_active: STOP before moving $owner.staged; an inactive service cannot be post-activation-tested without starting it. Validate the candidate with a >= 2.6 binary and use the >= 2.6 path, or make a separate deliberate temporary-start decision; do not leave an unvalidated config to load at the next start or boot" >&2; exit 1
  fi
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner is outside /etc/keyd; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    */../*|*/..|*.staged) echo "owner $owner is not a plain live config path; STOP" >&2; exit 1 ;;
  esac
  [ ! -L "$owner" ] || { echo "owner $owner is a symlink; STOP" >&2; exit 1; }
  now_active=$(systemctl is-active keyd 2>/dev/null || true)
  [ "$now_active" = "$was_active" ] || { echo "was_active is stale (now: $now_active); STOP, re-record step 1 before activating" >&2; exit 1; }
  candidate="$owner.staged"
  [ -e "$candidate" ] || { echo "candidate missing: $candidate; STOP" >&2; exit 1; }
  found=()
  for d in /etc/keyd "$(dirname "$candidate")"; do
    for s in "$d"/*.staged; do
      [ -e "$s" ] || continue
      dup=
      for f in ${found[@]+"${found[@]}"}; do
        [ "$f" = "$s" ] && dup=1
      done
      [ -n "$dup" ] || found+=( "$s" )
    done
  done
  if [ "${#found[@]}" -ne 1 ] || [ "${found[0]}" != "$candidate" ]; then
    echo "staged files are not exactly $candidate; inspect every *.staged file; STOP" >&2; exit 1
  fi
  sudo mv "$candidate" "$owner" || { echo "activation move failed; roll back (owner-only rollback below)" >&2; exit 1; }
  sudo systemctl restart keyd || { echo "restart failed; roll back (owner-only rollback below)" >&2; exit 1; }
  journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"
  ```

* **在現行 invocation 中驗證同一擁有者。** 在 >= 2.6 啟用之後、< 2.6 備援傾印
  無誤之後，或在延後情況下於下次啟動時執行此區塊（屆時重新執行；只要
  仍在延後，之後每次啟動都再重複）。此區塊先驗證 `was_active`
  （`active`|`inactive`，其他任何值皆停止），然後另外以目前狀態
  `now_active`（`now_active=$(systemctl is-active keyd ...)`）讀取當下狀態。
  `was_active`（與 `was_enabled`）維持不可變更的歷史還原狀態——絕不要
  覆寫它們來強行得到結果。與啟用區塊移動前的 stale 檢查不同——該檢查
  要求移動**前** `now_active` 等於 `was_active`——此區塊**不**要求相等：
  它判斷當時的目前狀態，因此原本 inactive 的服務一旦 active 就會被驗證。
  情況如下：目前 `active`（不論 `was_active` 為何）會驗證現行 invocation；
  目前 `inactive` 且 `was_active=inactive` 時印出**未驗證**（已延後）
  並以 0 結束——**不是**通過，還不要測試和弦（只有仍 inactive 才延後）；
  目前 `inactive` 且 `was_active=active` 時失敗（exit 1，還原）；
  任何其他目前狀態（`failed`、`activating`、`deactivating`、空值、
  unknown）也失敗——那不是延後：先調查，若狀態轉為 active 就重新執行
  此區塊，否則還原。驗證時要用肉眼檢查印出輸出的 `DEVICE` 行：相符
  必須針對內建 AT 鍵盤（`0001:0001`、AT Translated Set 2 keyboard），
  且必須指名 `$owner`（此類相符行恰好一行；下方有限定的 grep 是必要的，
  但不充分），且現行 invocation 中不得有 `error`／`failed` 行。任何不符
  或錯誤都以下方僅限擁有者的還原處理。只有在通過後，才測試
  Search+Backspace、左側 Alt+Backspace（若已啟用）與單按 Backspace——
  在刻意還原並以此方式重新驗證後，也要測試被還原和弦的穿透
  （passthrough）。在全新 shell 中，先執行還原區塊，並依步驟 1 記錄
  原樣重新輸入 `was_active`。

  ```bash
  # Fresh shell: recovery first (sets owner). Re-enter was_active unchanged; never overwrite it.
  : "${owner:?set owner in setup or the recovery block}"
  : "${was_active:?record it in step 1}"
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP" >&2; exit 1 ;;
  esac
  now_active=$(systemctl is-active keyd 2>/dev/null || true)
  case "$now_active" in
    active)
      inv=$(systemctl show -p InvocationID --value keyd 2>/dev/null || true)
      if [ -z "$inv" ] || [ "$inv" = "(null)" ]; then
        echo "keyd is active but has no current invocation id ('$inv'); STOP, roll back (owner-only rollback below)" >&2; exit 1
      fi
      journal=$(journalctl -b _SYSTEMD_INVOCATION_ID="$inv" 2>/dev/null) || { echo "journalctl failed for current invocation $inv; STOP, roll back (owner-only rollback below)" >&2; exit 1; }
      printf '%s\n' "$journal" | grep -iE 'DEVICE: (match|ignoring)|error|failed' || true
      if printf '%s\n' "$journal" | grep -qiE 'error|failed'; then
        echo "error or failed line(s) in the current invocation (see above); STOP, roll back (owner-only rollback below)" >&2; exit 1
      fi
      match_lines=$(printf '%s\n' "$journal" | grep -F "match" | grep -F "0001:0001" | grep -F -e " $owner " -e " $owner"$'\t' || true)
      match_count=$(printf '%s\n' "$match_lines" | grep -c . || true)
      if [ "$match_count" -ne 1 ]; then
        echo "expected exactly one current-invocation match line for 0001:0001 naming $owner, found $match_count; STOP, roll back (owner-only rollback below)" >&2; exit 1
      fi
      printf '%s\n' "$match_lines"
      echo "verified: the current invocation matched $owner for 0001:0001, with no error or failed lines"
      ;;
    inactive)
      if [ "$was_active" = inactive ]; then
        echo "NOT verified (deferred): was_active is inactive and keyd is still inactive, so this file is applied but has no current invocation to check; do not test chords yet; re-run this block after the next start"
      else
        echo "FAIL: was_active was active but keyd is now inactive; STOP, roll back (owner-only rollback below)" >&2; exit 1
      fi
      ;;
    *)
      echo "FAIL: unexpected current keyd state '$now_active' (was_active=$was_active); this is not a deferral; STOP, investigate the service state, re-run this verify block if it becomes active, otherwise roll back (owner-only rollback below)" >&2; exit 1
      ;;
  esac
  ```

* **還原（opt-in 還原，不是錯誤還原）：** 在暫存副本上使用相同流程——只暫存
  擁有者，依下方分支編輯暫存副本，然後依上方區塊驗證、啟用並重新驗證，
  任何錯誤都還原（下方僅限擁有者的還原）。此刻意的、重新驗證過的還原不同於
  下方錯誤還原，後者會在任何錯誤時還原快照的精確位元組。只套用與本次更新
  還原內容對應的還原子分支：只還原 Search 時不做任何 Alt 編輯（Alt 還原分支
  不適用）；只還原 Alt 時不做任何 `[meta:M]` 編輯（已插入的 Search 行分支
  不適用）。依分支，只還原本次更新新增或正規化的特定映射：

  * **先重新檢查：** 在暫存副本上重新執行上方檢查區塊——第一個 grep
    用於註解配對的發現，作用中歸屬 awk 只用於作用中歸屬／計數——依任何
    `:` 之前的確切名稱計算作用中的 alt／meta／altgr 同等標頭。只套用
    下方恰好一個符合本次更新所創造形狀的子分支。若你正在還原 Alt 且
    Alt 形狀為多個、含糊或混合——例如無後綴的 `[alt]` 段同時存在一個
    正向流程不會產出的未註解配對——由於需要有意合併而停止，不要在此做
    Alt 還原編輯；此 Alt 形狀停止只適用於還原 Alt 時，而只還原 Search
    時只由 Search／meta 形狀管轄。
  * **已取消註解的出貨版配對：** 將恰好兩行重新註解（`# [alt:A]` 與
    `# backspace = delete`）。此分支只適用於配對存在形狀：本次更新之前
    沒有 alt 同等段先存在。
  * **新插入的 `[alt:A]` 段：** 移除恰好已插入的標頭與綁定行。
    （這也涵蓋僅有 altgr 同等段先存在時插入的段落——無後綴的 `[altgr]`
    或 `[altgr:G]`：逐字保留該段。）
  * **合併至先前已存在的作用中 alt 同等段的綁定：** 只移除新增的
    `backspace = delete` 行（該行位在先前已存在的 alt 同等段中——
    `[alt:A]` 或無後綴的 `[alt]`）；標頭與所有先前已存在的綁定都保留，
    且無後綴的 `[alt]` 維持無後綴（絕不改名、刪除或重新註解它）。
    正向已存在層分支留作不起作用的任何註解配對或片段也保持不動。
  * **已正規化的部分／漂移配對：** 依其原始形狀，只還原本次更新新增或
    正規化的內容。正向正規化只在 alt 同等標頭計數為 0 時執行；若還原
    檢查（對照快照）顯示先前已有作用中的 alt 同等標頭，改依上方先重新
    檢查的防護停止：
    * 間距已漂移的註解配對（兩行都被註解、間距漂移或不相鄰）：將正規化
      後的配對重新註解；
    * 只有標頭被註解（`# [alt:A]`，綁定由正規化加入）：移除新增的綁定行，
      只將標頭重新註解（回到原始狀態）；
    * 只有綁定被註解（標頭由正規化插入）：移除已插入的標頭與綁定行——
      原本孤留的註解綁定不會逐位元組還原；
    * 作用中標頭加上被註解的綁定：不是正規化形狀（正向正規化只在
      alt 同等標頭計數為 0 時執行）——改見上方的合併綁定分支。
  * **已插入的 Search 行：** 若本次更新在單一恰好形式的 meta 同等段
    （`[meta:M]` 或無後綴的 `[meta]`）中插入了 `backspace = delete`，
    只移除該行；標頭維持不變（無後綴的 `[meta]` 維持無後綴）。
  * **造成停止的先前已存在綁定：** 絕不刪除它。（停止分支在此處未做任何編輯；
    將它視為有意合併，在本次更新之外處理。）
* **任何錯誤時：只還原擁有者。** 在任何啟用、重啟、解析或驗證失敗時立即執行：
  它只會從新快照還原 `$owner`、只移除 `$owner.staged`，並還原步驟 1 記錄的
  服務狀態（此處的 `enable` 只還原先前已啟用的服務；在服務情況內的重啟之前，
  若 `was_active` 是 `active`，舊的記憶體內設定仍在執行）。已記錄的
  `was_*` 值是此還原不可變更的歷史狀態；上方驗證區塊會另外讀取目前狀態
  （`now_active`），絕不覆寫它們。在全新 shell 中，先執行還原區塊。

  ```bash
  # Fresh shell: run the recovery block first (it sets owner and snap).
  : "${snap:?set snap from step 3}"
  : "${owner:?set owner in setup or the recovery block}"
  : "${was_enabled:?record it in step 1}"
  : "${was_active:?record it in step 1}"
  case "$was_enabled" in
    enabled|disabled) ;;
    *) echo "unexpected was_enabled '$was_enabled'; STOP, restore nothing here" >&2; exit 1 ;;
  esac
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP, restore nothing here" >&2; exit 1 ;;
  esac
  if ! [ -d "$snap" ] || ! sudo test -e "$snap/.complete"; then
    echo "snapshot missing or incomplete: $snap; STOP, restore/delete nothing" >&2; exit 1
  fi
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner is outside /etc/keyd; STOP, restore nothing" >&2; exit 1 ;;
  esac
  case "$owner" in
    */../*|*/..|*.staged) echo "owner $owner is not a plain live config path; STOP, restore nothing" >&2; exit 1 ;;
  esac
  [ ! -L "$owner" ] || { echo "owner $owner is a symlink; STOP, restore nothing" >&2; exit 1; }
  rel=${owner#/etc/keyd/}
  sudo test -e "$snap/$rel" || { echo "snapshot does not contain $rel ($snap/$rel); STOP, restore/delete nothing" >&2; exit 1; }
  candidate="$owner.staged"
  sudo cp -a "$snap/$rel" "$owner" || { echo "restore of $owner failed; STOP" >&2; exit 1; }
  sudo rm -f "$candidate" || { echo "removing $candidate failed; STOP" >&2; exit 1; }
  case "${was_enabled}-${was_active}" in
    enabled-active) sudo systemctl enable keyd || exit 1; sudo systemctl restart keyd || exit 1 ;;
    enabled-inactive) sudo systemctl enable keyd || exit 1; sudo systemctl stop keyd || exit 1 ;;
    disabled-active) sudo systemctl disable keyd || exit 1; sudo systemctl restart keyd || exit 1 ;;
    disabled-inactive) sudo systemctl stop keyd || exit 1; sudo systemctl disable keyd || exit 1 ;;
    *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2; exit 1 ;;
  esac
  ```

  在重啟 `keyd` 的還原之後，重新執行上方驗證區塊，確認還原後的擁有者
  是現行相符項。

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
