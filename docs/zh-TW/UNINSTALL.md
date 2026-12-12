<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🔄 系統復原與解除安裝指南 (Uninstallation & Rollback)

本專案具備備份還原（rollback）機制。所有透過
`setup.sh` 或各子模組安裝的檔案均受到 `/var/lib/cros-enablement/install-manifest.json`
與 `/var/backups/cros-enablement/` 的保護；通常會還原至安裝前狀態，但套件升級觸發的
force-refresh 會更新基準備份，此時還原的是更新後的基準（見下方「共享檔案、升級與降級」）。

---

## ⚡ 一鍵全自動解除安裝

在專案目錄下執行：

```bash
./setup.sh --uninstall
```

該指令會全自動執行：

1. 移除音訊 AVS 設定（`/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf`、`50-disable-suspend.conf` 與 `/usr/share/alsa/ucm2/conf.d/avs_*` fallback symlink）。
2. 移除 `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` 並重整硬體資料庫。
3. 移除 `/etc/udev/rules.d/60-cros-fp.rules`。
4. 移除電源管理調校（logind 設定與休眠輔助）。
5. 移除 EC 工具、電池保護服務（本機 85%，預設 90%）與休眠喚醒鉤子。
6. 移除顯示修復（還原 GRUB 的 `nomodeset` 移除、移除 CDCLK 自動修復服務與腳本；
   modprobe 共享檔案若仍由電源模組使用則保留，見下方；全自動流程電源先於顯示
   解除安裝，故顯示此時為最後擁有者，會還原／移除該檔案）。
7. 從**本專案首次安裝前的備份**還原每個檔案（重裝通常保留第一次備份；
   但套件升級等情況觸發的 force-refresh 會更新基準備份，此時還原的是
   更新後的基準，而非首次安裝前的原始檔案）。
8. 還原安裝器曾修改的 systemd 服務啟用/運作狀態（`thermald`、`tlp`、
   `c640-battery-limit.service` 等），並移除**安裝器新增的 plugdev 群組成員**
   （安裝前已存在、或仍被其他 udev 規則引用的成員資格會被保留）。
9. 移除指紋加密種子 `/var/lib/fprint/crfpmoc.key`，並提示發行版重裝原生
   `libfprint` 套件的指令。

---

## 🛠️ 單一模組獨立解除安裝

* **僅移除音訊 UCM 配置**：

  ```bash
  ./audio/install-audio.sh --uninstall
  ```

* **僅移除指紋 udev 規則、PAM 設定與 system-sleep hook**：

  ```bash
  ./fingerprint/install-fingerprint.sh --uninstall
  ```

  *（會還原備份的 `libfprint` 函式庫與 `60-cros-fp.rules`、將
  `pam_fprintd` 的 PAM 變更還原（`/etc/pam.d/sudo` 回到 stock、fprintd
  移出 `common-auth`）、移除 `fprintd-sleep.sh` system-sleep hook、移除
  `/var/lib/fprint/crfpmoc.key` 與安裝器新增的 plugdev 成員資格，並還原
  服務狀態。）*

* **僅移除鍵盤頂排映射**：

  ```bash
  ./keyboard/install-keyboard.sh --uninstall
  ```

* **僅移除電源管理調校**（logind 設定、休眠輔助、TLP 設定、thermald 服務啟用）：

  ```bash
  ./power/install-power.sh --uninstall
  ```

  > [!WARNING]
  > 移除電源模組後請**重新開機**（或登出再登入）——**不要**執行
  > `systemctl restart systemd-logind`。在有登入 session 的桌面環境中重啟
  > `systemd-logind` 會登出所有人（session leader 在 deserialization 時遺失），
  > 外觀上與系統當機完全相同（HP Chromebook 13 G1 實測，2026-08-18）。

* **僅移除 EC 工具與服務**（含電池保護 `c640-battery-limit.service`（本機 85%，預設 90%）與 `c640-ec-sleep.sh`）：

  ```bash
  ./ec/install-ec.sh --uninstall
  ```

* **僅移除顯示修復**（GRUB 的 `nomodeset` 移除、CDCLK 自動修復服務與腳本、modprobe 調校）：

  ```bash
  ./scripts/fix-graphics.sh --uninstall
  ```

  *（modprobe 共享檔案若仍由電源模組使用則保留，見下方「共享檔案、升級與降級」。）*

---

## 🧩 共享檔案、升級與降級

兩個檔案由不只一個模組部署，並透過 `/var/lib/cros-enablement/install-manifest.json`
中的 manifest `components` 清單參照計數：

* `/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf` — 音訊與電源模組共用
* `/etc/modprobe.d/99-hp-chell-power.conf` — 電源與顯示模組共用

單一模組解除安裝若不是最後一個擁有者，會保留共享檔案並記錄
`[KEPT SHARED FILE]`；只有最後一個擁有者的解除安裝才會還原記錄的備份
（檔案在安裝前不存在時則移除）。順序不影響結果，全自動
`./setup.sh --uninstall` 也只會還原／移除每個共享檔案一次。要查看全部
擁有者，請檢查 manifest 中該目標記錄的 `components` 欄位——
`scripts/backup-restore.sh --list` 只印出舊版的第一個 `component`，
不會列出全部擁有者。

最後一個擁有者還原的通常是首次安裝備份，但 force-refresh 重新建立
基準後例外：例如套件升級還原了檔案、安裝器因此刷新備份（如音訊安裝器
對 UCM 檔案的處理），還原時會還原刷新後的基準，而非首次安裝前的
原始檔案。

> [!WARNING]
> **從舊版升級**：舊版 manifest 記錄只列單一擁有者，即使兩個模組都
> 部署過該檔案也一樣。在任何單一模組解除安裝之前，請先確實（不要加
> `--dry-run`）重跑每個先前安裝過的共享部署模組安裝器：
> `./setup.sh --audio`、`./setup.sh --power`、`./setup.sh --graphics`
> （或 `./scripts/fix-graphics.sh`），適用者皆然。真正執行能登記全部
> 擁有者而不更動基準備份；`--dry-run` 不登記任何擁有者。新版 rollback
> 也會依其他 manifest 證據（對方模組的其他記錄／服務／群組）惰性地
> 補上共同擁有者並記錄 `[MATERIALIZED CO-OWNER]`——仍請事後重跑對方
> 安裝器確認擁有權。全自動解除安裝不需要此調和。

> [!WARNING]
> **降級**：降級到舊版 checkout 前，請先用**新版**程式碼執行全自動
> `./setup.sh --uninstall`。舊版只讀第一個擁有者（`component`）：只有由
> 該第一／舊版記錄擁有者執行的單一模組解除安裝，才會破壞性地移除／還原
> 仍由其他模組擁有的共享檔案——非第一擁有者的解除安裝在舊版配對邏輯下
> 對該記錄為無操作；舊版 `manifest_add_entry` 只會替換（而非合併）其
> 寫入的記錄（如 force-refresh／直接新增路徑），該處會遺失共同擁有者
> 與基準備份，一般非 force 重跑則因舊版 aware early-return 而保留
> 記錄。若已在裝有模組的狀態下降級，請回到新版在那邊執行全自動
> 解除安裝；舊版程式碼僅全自動（`all`）解除安裝是安全的最終狀態。

`scripts/backup-restore.sh` 是 manifest rollback 工具：
`./scripts/backup-restore.sh --list` 列出記錄與備份，
`./scripts/backup-restore.sh --rollback [COMP]` 還原單一元件
（省略時為 `all`）。如上所述，其 `--list` 只顯示舊版的第一個
`component`；共享檔案的全部擁有者請查 manifest 的 `components` 欄位。

---

## ⌨️ keyd 還原（選用的 F1-F10 層）

鍵盤安裝器與 `setup.sh --uninstall` 只處理 `hwdb` 檔案；選用的 `keyd` 設定需另行管理。若依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) 操作（中文版：`keyboard/README.zh-TW.md`），請使用它印出的快照路徑（`/etc/keyd.bak.XXXXXXXX`）與安裝前記錄的服務狀態。請在子 shell 或專用的 root shell 中執行下列區塊：`exit 1` 會關閉執行它的 shell。

```bash
snap=/etc/keyd.bak.XXXXXXXX   # 安裝時印出的快照
[ -d "$snap" ] && sudo test -e "$snap/.complete" || { echo "snapshot missing or incomplete: $snap" >&2; exit 1; }

# 還原暫存時持久化的變更清單：陣列本身不會在全新 shell 或重開機後保留。
if sudo test -e "$snap/changed.list"; then
  mapfile -t changed < <(sudo cat "$snap/changed.list")
else
  echo "WARNING: $snap/changed.list is missing: files you changed may NOT be restored" >&2
fi
files=(/etc/keyd/chell.conf ${changed[@]+"${changed[@]}"})
for f in "${files[@]}"; do
  case "$f" in
    /etc/keyd/*)
      rel=${f#/etc/keyd/}
      if sudo test -e "$snap/$rel"; then
        sudo cp -a "$snap/$rel" "$f"
      else
        sudo rm -f "$f"   # 原本不存在 -> 移除
      fi
      ;;
    *)
      echo "SKIP $f: outside the snapshot; restore it from your own backup" >&2
      ;;
  esac
done
for f in "${files[@]}"; do
  sudo rm -f "$f.staged"   # 暫存檔從未生效
done

# 還原先前的服務狀態（四種情況）
: "${was_enabled:?record the prior state}"   # 來自 `systemctl is-enabled keyd`
: "${was_active:?record the prior state}"    # 來自 `systemctl is-active keyd`
case "${was_enabled}-${was_active}" in
  enabled-active)    sudo systemctl enable keyd && sudo systemctl restart keyd ;;
  enabled-inactive)  sudo systemctl enable keyd && sudo systemctl stop keyd ;;
  disabled-active)   sudo systemctl disable keyd && sudo systemctl restart keyd ;;
  disabled-inactive) sudo systemctl stop keyd && sudo systemctl disable keyd ;;
  *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2 ;;
esac
```

不要刪除較舊的快照。`sudo rsync -a --delete --exclude='/.complete' --exclude='/changed.list' "${snap:?set snapshot path}/" /etc/keyd/` 僅限最後手段：它會刪除快照後新增的檔案，請先確認（並非必要步驟）。

沒有可用的快照時，還原流程無法還原任何東西：**不要**以還原為名刪除生效中的檔案。只有在你曾建立 `/etc/keyd/chell.conf` 時，手動移除它才算還原保證之外的手動清理；否則請從自己的備份還原，並手動重建編輯過的 `[ids]` 行。`/etc/keyd` 以外的檔案永遠不在快照中（`SKIP` 分支）：請從自己的備份還原。

若設定錯誤導致無法打字，keyd 的緊急序列（同時按住 `Backspace` + `Escape` + `Enter`）**只是緊急停止**：不會還原檔案，且服務仍啟用時，下次啟動／開機仍會載入壞設定。請先保留 root shell 或第二個 TTY。X11 使用者在重啟 keyd 後可能需重新套用 `setxkbmap`。

---

## 🔋 附註：電池保護服務（本機 85%，預設 90%）

`./ec/install-ec.sh --enable-battery-limit` 會安裝並啟動 `c640-battery-limit.service`，
將電池充電上限維持在 85%（預設 90%）以延長壽命。執行 `./ec/install-ec.sh --uninstall` 或
`./setup.sh --uninstall` 時會一併移除。

> [!NOTE]
> **解除安裝後之狀態還原**：解除安裝時會全自動將充電模式恢復為標準 100% 完整充電
> （`battery-full`）並還原自動風扇溫控（`fan-auto`）。`plugdev`
> 群組本身不會被移除（其他元件或系統套件可能仍依賴它），只會移除安裝器
> 新增的成員資格。`/dev/cros_ec` 會維持 `0660` 權限直到裝置重新插拔或重開機。

## 📦 發行版原生套件還原

若您曾編譯並安裝過 `crfpmoc` 的 `libfprint`，可透過系統套件管理員重新安裝發行版
原生版本：

* **Ubuntu / Debian**:

  ```bash
  sudo apt install --reinstall -y libfprint-2-2
  ```

* **Fedora**:

  ```bash
  sudo dnf reinstall -y libfprint
  ```

* **Arch Linux**:

  ```bash
  sudo pacman -S --overwrite='*' libfprint
  ```

* **openSUSE**:

  ```bash
  sudo zypper install --force libfprint-2-2
  ```
