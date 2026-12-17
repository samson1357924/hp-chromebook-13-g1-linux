<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🔄 系統復原與解除安裝指南 (Uninstallation & Rollback)

執行 `bash setup.sh --uninstall` 會移除本專案安裝的元件。安裝器所變更的檔案
均備份至 `/var/backups/cros-enablement/`，並以清單
（`/var/lib/cros-enablement/install-manifest.json`）記錄。還原僅涵蓋
清單中已記錄的檔案備份與 systemd 服務狀態；服務狀態還原採盡力而為
（詳見下方限制說明），即使 `systemctl` 失敗記錄仍會被消耗，因此若服務
未恢復請手動確認。並非整機快照。

解除安裝前，請先檢查已記錄的內容：

```bash
bash ./scripts/backup-restore.sh --list
```

請以一般使用者執行解除安裝（腳本內部會使用 `sudo`），或從與安裝時相同
的帳號執行 `sudo bash setup.sh --uninstall`。腳本透過 `get_real_user()`
解析呼叫者，優先採用 `SUDO_USER`，但當其為 `root` 時會忽略，因此從您的
帳號執行 `sudo -i` 仍算您本人。在以 `root` 執行且未設定 `SUDO_USER`
的 shell（例如 `su -` 或主控台 root）中，呼叫者為 `root`：使用者
session 區塊仍會以 `root` 執行（而非略過），且 `root` 不會被移除
`plugdev` 成員資格（成員資格保留）。

---

## 一鍵全自動解除安裝

在專案目錄下執行：

```bash
bash setup.sh --uninstall
```

移除項目：（此順序非執行順序）

1. 移除音訊 AVS 設定（`/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf`、`50-disable-suspend.conf` 與 `/usr/share/alsa/ucm2/conf.d/avs_*` fallback symlink；PCM 索引修補會經由清單 rollback）。
2. 移除 `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb`，並在 rollback 後以
   `systemd-hwdb update` 與 udev trigger 重新產生 hwdb 資料庫。
3. 移除電源管理調校（logind 設定）。
4. 移除 EC 工具、電池保護服務（已設定的上限，預設 90%，有效 20-95）與
   `c640-ec-sleep.sh` 睡眠/喚醒鉤子。
5. 移除圖形修正（nomodeset 移除）。
   **限制：圖形解除安裝僅還原/移除清單中已記錄的檔案（包含已記錄的 `/etc/default/grub`），並停用 `chell-cdclk-fix.service`；電源解除安裝亦然，僅 rollback 已記錄的檔案（包括若由 power 持有記錄的共用 modprobe conf）；兩者都不會重新產生 bootloader 設定或 initramfs，且手動的 Fedora BLS/`grubby` 編輯不在清單中。rollback 已還原／移除檔案後，請依 [疑難排解與常見陷阱 FAQ](TROUBLESHOOTING.md) 第 9 節標準程序執行一次最終的成功重新產生與 initramfs 重建（Debian/Ubuntu：`sudo update-grub` + `sudo update-initramfs -u -k all`；Fedora：以 `sudo less /var/backups/chell/grubby-before.txt` 讀取基線，並讀取 `/var/backups/chell/grubby-before.d/` 下的各 kernel 記錄（絕不重新覆寫兩者），僅逐條目還原實際不同的項目／參數（見清單後的還原說明），再執行 `sudo dracut --regenerate-all --force`；openSUSE：`sudo grub2-mkconfig -o /boot/grub2/grub.cfg` + `sudo dracut --regenerate-all --force`；Arch：`sudo grub-mkconfig -o /boot/grub/grub.cfg` + `sudo mkinitcpio -P`；NixOS：還原 `configuration.nix` 中的 `boot.kernelParams`／`boot.extraModprobeConfig` + `sudo nixos-rebuild switch`；systemd-boot：僅從 `/var/backups/chell/systemd-boot/` 還原選定條目（UKI：`bootctl`／原生工具；沒有備份：不得憑空還原）+ 發行版 initramfs 重建），驗證實際啟動條目，並僅在重新產生與重建都成功時才重新開機——在此之前，還原的 `nomodeset` 或 modprobe conf 可能尚未生效。重新開機後請以 `cat /proc/cmdline` 與 `cat /sys/module/i915/parameters/enable_psr /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc` 驗證。**
   之後的後備清理還會無條件移除 `/usr/local/bin/chell-cdclk-fix.sh` 與
   `/etc/systemd/system/chell-cdclk-fix.service`，因此可能刪掉 rollback
   剛還原的既有副本，或 rollback 因無備份而保留的副本。請確認指令輸出：
   `bash setup.sh --uninstall` 不會因圖形步驟失敗而失敗或回報錯誤。
6. 從清單記錄的檔案備份還原，並還原安裝器曾修改的 systemd 服務啟用/運作
   狀態（`thermald`、`tlp`、`c640-battery-limit.service` 等）；服務狀態還原採
   盡力而為，即使 `systemctl` 失敗記錄仍會被消耗，若服務未恢復請手動確認。
   同時移除安裝器新增的 `plugdev` 成員資格（安裝前已存在的成員資格會被保留）。

   Rollback 僅還原清單中已記錄的檔案備份；通常重裝會保留最早記錄的備份，
   因此 rollback 還原專案介入前的版本。**例外：**在重新修補已變更的檔案前
   （例如 `alsa-ucm-conf` 或其他套件升級後、或套件/使用者已取代檔案的 audio
   UCM/PCM 檔案），安裝器會刷新該備份，rollback 改為還原刷新後較新的套件
   版本。Rollback 僅涵蓋已記錄的目標與服務狀態；服務狀態還原採盡力而為，
   即使 `systemctl` 失敗記錄仍會被消耗，若服務未恢復請手動確認。它並非
   無條件的整機快照，未追蹤的副作用不在涵蓋範圍。關於 `plugdev`：僅移除
   呼叫者（`get_real_user`，優先採用 `SUDO_USER`）的成員資格，且僅限該使用者
   就是安裝時記錄的使用者、並由安裝器新增者；安裝前已存在的成員資格會被
   保留；若 `/etc/udev/rules.d/` 仍有其他規則引用 `GROUP="plugdev"`，也會保留。

Fedora BLS/`grubby` 還原（僅還原與 QUICKSTART／第 9 節儲存一次的基線不同的
條目／參數，或與後來安裝 kernel 的個別記錄不同者；基線非空時絕不覆寫）：

```bash
sudo less /var/backups/chell/grubby-before.txt
# 重新取得目前快照；若為空請停止（絕不 diff 過期資料）：
sudo rm -f /var/backups/chell/grubby-current.txt
if sudo test -s /var/backups/chell/grubby-before.txt &&
  sudo sh -c 'grubby --info=ALL > /var/backups/chell/grubby-current.txt.tmp &&
  [ -s /var/backups/chell/grubby-current.txt.tmp ] &&
  mv /var/backups/chell/grubby-current.txt.tmp /var/backups/chell/grubby-current.txt'; then
  sudo diff -u /var/backups/chell/grubby-before.txt /var/backups/chell/grubby-current.txt
  # 基線之後安裝的 kernel：其變更前記錄
  # （目錄權限為 700：請在 sudo 內以 root 展開 glob，勿在您的 shell 展開）
  sudo sh -c 'set -- /var/backups/chell/grubby-before.d/*.txt
    [ -e "$1" ] || { echo "no per-kernel records under /var/backups/chell/grubby-before.d/"; exit 0; }
    grep -H -E "^(kernel|args)=" -- "$@"'
  # 逐條目，僅還原實際不同的參數（絕不使用
  # --update-kernel=ALL 還原：它會重寫所有條目）：
  sudo grubby --info=ALL | grep -E '^(kernel|args)='
  kernel="/boot/vmlinuz-<version>"   # 該條目的確切 kernel= 路徑
  token="<token>"                   # 要還原或移除的確切參數
  # 佔位符未取代前一律停止（請先取代兩者）：
  case "$kernel" in *'<version>'*) echo "STOP: replace <version> first." >&2; false;; esac &&
  { [ "$token" != '<token>' ] || { echo "STOP: replace <token> first." >&2; false; }; } &&
  # 還原參數（兩個指令擇一，另一個保持註解）：
  sudo grubby --update-kernel="$kernel" --args="$token" &&
    sudo grubby --info="$kernel" | grep -E '^(kernel|args)=' &&
    sudo grubby --info="$kernel" | grep -E '^args=' | grep -qw -- "$token" &&
    sudo dracut --regenerate-all --force
  # 若要改為移除參數：
  # sudo grubby --update-kernel="$kernel" --remove-args="$token" &&
  #   info="$(sudo grubby --info="$kernel")" &&
  #   printf '%s\n' "$info" | grep -Fx "kernel=\"$kernel\"" &&
  #   args_line="$(printf '%s\n' "$info" | grep -E '^args=')" &&
  #   printf '%s\n' "$args_line" &&
  #   ! printf '%s\n' "$args_line" | grep -qw -- "$token" &&
  #   sudo dracut --regenerate-all --force
else
  echo "STOP: baseline missing/empty or snapshot failed - no boot-config changes." >&2
  false
fi
```

若基線缺失或為空，或 `/var/backups/chell/grubby-current.txt` 缺失或為空，
區塊會停止。不在基線中的條目（例如後來安裝的 kernel）：請先檢查
`/var/backups/chell/grubby-before.d/vmlinuz-<version>.txt`——修復流程會在首次
編輯該 kernel 前，於該處儲存經驗證的變更前記錄，且絕不覆寫。若記錄存在，
請依該記錄逐條目還原，並使用確切的 kernel 路徑；若不存在，不要猜測——請與
發行版預設值或自己的記錄比對，只編輯您能證明的內容。若基線檔案
`/var/backups/chell/grubby-before.txt` 本身不存在，代表沒有任何已記錄的
內容可還原：不要猜測舊參數；請依自己的記錄或發行版預設值重建、重新產生，
並以 `cat /proc/cmdline` 驗證。

文件中記載的修復只變更一個明確條目，因此不會重寫共用的預設命令列。若您
自行使用了 `--update-kernel=ALL`，也請將 `/etc/kernel/cmdline`（Fedora/BLS）
與 `/etc/default/grub`（Debian/GRUB）中的 `GRUB_CMDLINE_LINUX` 與您自己的
變更前記錄比對，若有變更請還原（修復流程會留下 `/etc/default/grub.bak.*`
備份）；之後重新產生 bootloader 與 initramfs。

systemd-boot
還原（僅還原選定條目；備份目錄由疑難排解第 9 節流程建立）：

```bash
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
entry="$entries/ENTRY_ID"   # 您曾變更的同一個條目
backup="/var/backups/chell/systemd-boot/$(basename "$entry")"   # 唯讀：絕不編輯
token="nomodeset"   # 此還原唯一處理的參數
op=remove           # 此還原僅撤銷修復，不會新增
if ! sudo test -r "$backup" || ! sudo test -r "$entry"; then
  echo "STOP: cannot read $backup or $entry - nothing restored." >&2
  false
elif [ "$(sudo grep -c '^options ' "$backup" || true)" -ne 1 ] ||
     [ "$(sudo grep -c '^options ' "$entry" || true)" -ne 1 ]; then
  echo "STOP: $backup or $entry does not have exactly one options line - fix it by hand." >&2
  false
else
  struct_raw="$(sudo diff -u "$backup" "$entry")"
  struct_rc=$?
  struct_diff="$(printf '%s\n' "$struct_raw" | grep -E '^[+-]' | grep -vE '^(---|\+\+\+|[+-]options )' || true)"
  if [ "$struct_rc" -gt 1 ]; then
    echo "STOP: could not read or diff $backup and $entry - fix it by hand." >&2
    false
  elif [ -n "$struct_diff" ]; then
    echo "STOP: $entry differs from the backup by more than the options line." >&2
    echo "Inspect with: sudo diff -u \"$backup\" \"$entry\"; fix the entry by hand." >&2
    false
  else
    ok=1
    old="$(sudo sed -n 's/^options //p' "$backup")" || ok=
    cur="$(sudo sed -n 's/^options //p' "$entry")" || ok=
    d_raw="$(diff -u <(printf '%s\n' "$old" | tr ' ' '\n' | sed '/^$/d' | sort) \
                    <(printf '%s\n' "$cur" | tr ' ' '\n' | sed '/^$/d' | sort))"
    rc=$?
    d="$(printf '%s\n' "$d_raw" | grep -E '^[+-][^+-]' || true)"
    if [ -z "$ok" ] || [ "$rc" -gt 1 ]; then
      echo "STOP: could not read or diff the options lines - reconcile by hand." >&2
      false
    elif [ "$d" = "-$token" ] && [ "$op" = remove ]; then
      sudo sed -i '/^options /s/$/ '"$token"'/' "$entry"
    elif [ "$d" = "+$token" ] && [ "$op" = add ]; then
      sudo sed -i -E '/^options /{s/(^| )'"$token"'( |$)/\1/; s/ +$//}' "$entry"
    elif [ -z "$d" ]; then
      echo "Nothing to undo for $token."
    else
      echo "STOP: entry changed since the backup - reconcile by hand:" >&2
      printf '%s\n' "$d" >&2
      false
    fi &&
      sudo grep -H '^options' "$entry" &&
      sudo bootctl list
  fi
fi
```

備份只寫入一次，因此絕不要整個條目複製回去：kernel 更新後備份可能已過期，
會連 `kernel=`／`initrd=` 一起還原，而不只是 `options`。上方區塊僅在結構差異
只有 `options` 行時才會繼續，且只還原 `nomodeset`（它唯一變更的參數），
絕不把備份行寫回，也絕不編輯備份，因此後來新增的 `resume=` 等參數會保留。
若顯示 `STOP`，請 diff 兩個檔案、手動修正該條目後再繼續。

區塊中的 `ENTRY_ID` 是 `bootctl list` 顯示的完整條目檔名（例如
`arch.conf`），包含副檔名。

指令優先採用 `bootctl --print-boot-path`（可辨識 XBOOTLDR），其次回退至
`bootctl --print-esp-path`，最後才使用 `/boot`；若 `bootctl` 兩者都無法
回報，且您的 ESP 掛載於 `/efi` 或 `/boot/efi`，請改用該路徑。

UKI（Type #2 條目）的命令列內建於 `.efi` 映像：不要手動編輯條目或 UKI，
請變更 `/etc/kernel/cmdline`（或您的 ukify／`kernel-install` 設定）並以
`kernel-install`／發行版工具重新產生，再以 `bootctl` 驗證。若
`/var/backups/chell/systemd-boot/` 沒有該條目的備份，不得憑空還原：請依
自己的記錄或發行版預設值重建參數、重新產生，並以 `sudo bootctl list` 與
`cat /proc/cmdline` 驗證。

完整解除安裝也會移除 logind drop-in，因此請先重新開機，再預期先前的 lid policy 恢復。

---

## 單一模組獨立解除安裝

部分檔案在元件間共用（power/graphics 共用的 modprobe conf，以及
audio/power 共用的 `50-disable-suspend.conf`），僅記錄於其中一個元件之下
（由最先記錄該檔案的安裝器持有記錄（後續非 force 重裝會保留原記錄與備份）），因此單獨解除另一元件時，共用檔案可能
保留，完整解除安裝的順序會處理這些檔案。

* **僅移除音訊 UCM 設定**：

  ```bash
  bash ./audio/install-audio.sh --uninstall
  ```

* **僅移除鍵盤頂排映射**：

  ```bash
  bash ./keyboard/install-keyboard.sh --uninstall
  ```

* **僅移除電源管理調校**（logind 設定、TLP 設定、thermald 服務啟用）：

    !!! warning
        移除電源模組後請**重新開機**，再預期 lid policy 變更生效——**不要**執行
        `systemctl restart systemd-logind`。在有登入 session 的桌面環境中重啟
        `systemd-logind` 會登出所有人（session leader 在 deserialization 時遺失），
        外觀上與系統當機完全相同（HP Chromebook 13 G1 實測，2026-08-18）。

  ```bash
  bash ./power/install-power.sh --uninstall
  ```

  rollback 後請依 [疑難排解與常見陷阱 FAQ](TROUBLESHOOTING.md) 第 9 節標準程序
  執行一次最終的成功 bootloader 重新產生與 initramfs 重建（例如
  Debian/Ubuntu：`sudo update-grub` + `sudo update-initramfs -u -k all`；
  Fedora：`sudo dracut --regenerate-all --force`；Arch：
  `sudo grub-mkconfig -o /boot/grub/grub.cfg && sudo mkinitcpio -P`），
  驗證實際啟動條目，並僅在重新產生與重建都成功時才重新開機。rollback 僅
  還原已記錄的檔案：不要重新執行安裝時的核心參數變更。

* **僅移除 EC 工具與服務**（含電池保護 `c640-battery-limit.service`
  （已設定的上限，預設 90%，有效 20-95）與 `c640-ec-sleep.sh`）：

  ```bash
  ./ec/install-ec.sh --uninstall
  ```

* **僅移除圖形修正**（**見上方一鍵解除安裝中的圖形限制**；rollback 後請依疑難排解第 9 節執行一次最終的成功 bootloader 重新產生與 initramfs 重建，僅在兩者都成功時才重新開機；共用 modprobe conf 若記錄於 power 之下，可能保留，若 power 之後移除／還原它，請在該之後再次執行重新產生與重建，僅在兩者都成功時才重新開機；Fedora BLS/`grubby` 編輯不在清單中——請依第 9 節僅還原您自己已儲存的變更）：

  ```bash
  bash ./scripts/fix-graphics.sh --uninstall
  ```

---

## keyd 還原（選用的 F1-F10 層）

鍵盤安裝器與 `bash setup.sh --uninstall` 只處理 `hwdb` 檔案；選用的 `keyd` 設定需另行管理。若依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) 操作（中文版：[keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)），請使用它印出的快照路徑（`/etc/keyd.bak.XXXXXXXX`）與安裝前記錄的服務狀態。請在子 shell 或專用的 root shell 中執行下列區塊：`exit 1` 會關閉執行它的 shell。

```bash
snap=/etc/keyd.bak.XXXXXXXX   # 安裝時印出的快照
[ -d "$snap" ] && sudo test -e "$snap/.complete" || { echo "snapshot missing or incomplete: $snap" >&2; exit 1; }

# 還原暫存時持久化的變更清單：陣列本身不會在全新 shell 或重新開機後保留。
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
  *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2; false ;;
esac
```

不要刪除較舊的快照。`sudo rsync -a --delete --exclude='/.complete' --exclude='/changed.list' "${snap:?set snapshot path}/" /etc/keyd/` 僅限最後手段：它會刪除快照後新增的檔案，請先確認（並非必要步驟）。

沒有可用的快照時，還原流程無法還原任何東西：**不要**以還原為名刪除生效中的檔案。只有在您曾建立 `/etc/keyd/chell.conf` 時，手動移除它才算還原保證之外的手動清理；否則請從自己的備份還原，並手動重建編輯過的 `[ids]` 行。`/etc/keyd` 以外的檔案永遠不在快照中（`SKIP` 分支）：請從自己的備份還原。

若設定錯誤導致無法打字，keyd 的緊急序列（同時按住 `Backspace` + `Escape` + `Enter`）**只是緊急停止**：不會還原檔案，且服務仍啟用時，下次啟動／開機仍會載入壞設定。請先保留 root shell 或第二個 TTY。X11 使用者在重啟 keyd 後可能需重新套用 `setxkbmap`。

---

## 電池保護服務附註

`./ec/install-ec.sh --enable-battery-limit` 會安裝並啟動 `c640-battery-limit.service`，
將電池充電上限維持在設定值（預設 90%，傳入 `85` 則為 85%）以延長壽命。執行 `./ec/install-ec.sh --uninstall` 或
`bash setup.sh --uninstall` 時會一併移除。

!!! note
    <!-- markdownlint-disable MD046 -->
    **解除安裝後之狀態還原**：即使是僅安裝工具的情況，也會包含 EC 控制工具；
    它與選用的電池保護服務彼此獨立。就安裝器持有的記錄而言，解除安裝會先
    嘗試停止並停用電池保護服務，再使用已安裝的 `/usr/local/bin/c640-ec-control`
    檢查電池充電還原與自動風扇還原，固定目標分別為 `battery-full` 與
    `fan-auto`；之後才回復已安裝檔案及先前的服務狀態。成功還原後再次執行
    解除安裝，已還原的既有服務會保留原狀：停用僅會針對清單中記錄為安裝器
    持有的服務執行（單憑先前嘗試尚待還原並不會停用服務）；硬體模式還原僅會透過清單中記錄的工具執行，或在電池／風扇模式仍待還原但工具記錄已被消耗時，改經專案目錄腳本（`./scripts/c640-ec-control.sh`，絕不會使用已安裝路徑上還原的安裝前二進位檔）執行；當未追蹤的還原後服務
    正在運作時會略過。

    若停用受管理的服務失敗，解除安裝會先確認服務是否已停止。若服務仍在執行或
    無法確認狀態，便會保留檔案與待還原的電池、風扇紀錄。請先執行
    `sudo systemctl stop c640-battery-limit.service`，再重試解除安裝。
    先前待處理的 daemon-reload 此時可能已完成。若確認服務已停止，則繼續清理。
    若無法儲存待還原的項目，安裝器會保留檔案和擁有權紀錄。請先修復清單的
    儲存位置，再重試。
    <!-- markdownlint-enable MD046 -->

    解除安裝會保留未追蹤的服務和工具。若要自行停用未追蹤的電池服務，請執行
    `sudo systemctl disable --now c640-battery-limit.service`。如需還原硬體模式，
    請執行 `sudo ./scripts/c640-ec-control.sh battery-full` 與
    `sudo ./scripts/c640-ec-control.sh fan-auto`。

    停止服務時會嘗試還原硬體模式。回復流程先還原備份檔案，再重新載入 systemd
    並恢復先前的服務狀態。原本運作中的服務可能再次套用自己的設定。若服務仍在
    執行，安裝器會重新啟動服務，讓它讀取還原後的檔案，並在確認 InvocationID
    更新後才移除紀錄。若硬體或服務還原失敗，解除安裝會回報部分完成。
    若服務還原失敗，會保留清單中的服務紀錄以供重試。
    新記錄的 EC 電池服務狀態會區分僅執行中與持久啟用；舊式僅含布林值的記錄
    無法區分，因此會將「已啟用」視為持久啟用。若工具不存在（例如重複解除
    安裝）且無待處理的還原失敗，則略過還原；先前失敗的還原會被保留，並改由專案目錄的腳本（`./scripts/c640-ec-control.sh`）重試。之後請以 `./scripts/c640-ec-control.sh status` 確認
    （已安裝的副本可能已遭移除）。移除後，只重試回報失敗的模式：在專案目錄執行
    `sudo ./scripts/c640-ec-control.sh battery-full` 和／或
    `sudo ./scripts/c640-ec-control.sh fan-auto`。若停用服務失敗，且回復流程
    未刻意恢復先前的服務狀態，請執行
    `sudo systemctl disable --now c640-battery-limit.service`，即使服務看似已
    停止也要執行，因為它仍可能設為開機啟用。依序以
    `sudo systemctl is-active c640-battery-limit.service` 和
    `sudo systemctl is-enabled c640-battery-limit.service` 確認服務已停止且
    未啟用，再依賴或重試 `battery-full`。不要覆蓋刻意恢復的先前服務狀態；
    若服務恢復為先前的運作中狀態，請勿重試 `battery-full`；該服務可能套用
    自己的政策。`ectool` 是 sysfs-only 安裝的選用依賴，但 `fan-auto` 需要它；
    即使從未手動調整風扇，也可能因此失敗。重試 `fan-auto` 前，請確認
    `ectool` 已安裝，且可在 `sudo` 環境下使用。`plugdev` 群組本身不會被移除
    （其他元件或系統套件可能仍依賴它），僅移除安裝時記錄的使用者（即呼叫者）
    的成員資格，且僅限安裝器新增者（安裝前已存在的會保留），並且
    `/etc/udev/rules.d/` 沒有其他規則仍引用 `GROUP="plugdev"` 時才移除。
    `/dev/cros_ec` 會維持 `0660` 權限直到裝置重新插拔或重新開機。
