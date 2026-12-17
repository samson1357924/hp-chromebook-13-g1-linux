<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🔄 系統復原與解除安裝指南 (Uninstallation & Rollback)

執行 `bash setup.sh --uninstall` 會移除本專案安裝的元件。安裝器所變更的檔案
均備份至 `/var/backups/cros-enablement/`，並以清單
（`/var/lib/cros-enablement/install-manifest.json`）記錄。還原涵蓋
清單中已記錄的檔案備份與 systemd 服務狀態（詳見下方限制說明）；成功的
服務狀態記錄會被消耗，若 `systemctl` 動作失敗，該服務記錄會保留在
manifest 中供重試，且 rollback 會以非零狀態結束，因此若服務未恢復請
手動確認。並非整機快照。

解除安裝前，請先檢查已記錄的內容：

```bash
bash ./scripts/backup-restore.sh --list
```

`--list` 只印出每筆記錄舊版的第一個 `component`，不會列出共享檔案的全部擁有者。
共享檔案請檢查 manifest 中該檔案的 `components` 清單（見下方「共享檔案、升級與降級」）。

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
5. 移除圖形修正（nomodeset 移除）：還原清單中已記錄的圖形檔案（包含已記錄的 `/etc/default/grub`）、透過 manifest 服務階段還原 `chell-cdclk-fix.service` 的已記錄 systemd 狀態，且僅在 graphics 是最後擁有者時還原／移除共用 modprobe conf（全自動流程先解除 power 再解除 graphics，因此 graphics 為最後擁有者）。
   **限制：圖形解除安裝僅還原/移除清單中已記錄的檔案；電源解除安裝亦然，僅 rollback 已記錄的檔案（包括若 power 仍持有共用 modprobe conf 的擁有權）；兩者都不會重新產生 bootloader 設定或 initramfs，且手動的 Fedora BLS/`grubby` 編輯不在清單中。rollback 已還原／移除檔案後，請依 [疑難排解與常見陷阱 FAQ](TROUBLESHOOTING.md) 第 9 節標準程序執行一次最終的成功重新產生與 initramfs 重建（Debian/Ubuntu：`sudo update-grub` + `sudo update-initramfs -u -k all`；Fedora：以 `sudo less /var/backups/chell/grubby-before.txt` 讀取基線，並讀取 `/var/backups/chell/grubby-before.d/` 下的各 kernel 記錄（絕不重新覆寫兩者），僅逐條目還原實際不同的項目／參數（見清單後的還原說明），再執行 `sudo dracut --regenerate-all --force`；openSUSE：`sudo grub2-mkconfig -o /boot/grub2/grub.cfg` + `sudo dracut --regenerate-all --force`；Arch：`sudo grub-mkconfig -o /boot/grub/grub.cfg` + `sudo mkinitcpio -P`；NixOS：還原 `configuration.nix` 中的 `boot.kernelParams`／`boot.extraModprobeConfig` + `sudo nixos-rebuild switch`；systemd-boot：僅從 `/var/backups/chell/systemd-boot/` 還原選定條目（UKI：`bootctl`／原生工具；沒有備份：不得憑空還原）+ 發行版 initramfs 重建），驗證實際啟動條目，並僅在重新產生與重建都成功時才重新開機——在此之前，還原的 `nomodeset` 或 modprobe conf 可能尚未生效。重新開機後請以 `cat /proc/cmdline` 與 `cat /sys/module/i915/parameters/enable_psr /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc` 驗證。**
   已記錄的 `/usr/local/bin/chell-cdclk-fix.sh` 與
   `/etc/systemd/system/chell-cdclk-fix.service` 檔案由 rollback 還原／移除。
   舊版 manifest 若有已記錄且由安裝器建立的單一擁有者 unit 檔案
   （`was_existing: false`）但沒有符合的服務狀態記錄，解除安裝會在移除檔案前對
   `chell-cdclk-fix.service` 執行確認式停用／停止；若 teardown 失敗，或
   manifest／服務狀態格式錯誤、重複、
   無法讀取或不明確，檔案、記錄與 pending marker 都會保留，解除安裝以非零狀態
   結束。已記錄的既有 unit 檔案會從備份還原，不直接變更 unit 狀態；manifest
   仍存在時，未記錄的殘留會保留（可能為已還原的原始檔）。只有真正的舊版殘留
   （無 manifest、未記錄、不在既有 marker 中）才會在 fallback 移除前使用確認式
   停用／停止；teardown 失敗時保留檔案。失敗會被回報：若圖形步驟失敗，
   `bash setup.sh --uninstall` 會以非零狀態結束並記錄
   `One or more components failed to uninstall; check log.`。
6. 從清單記錄的檔案備份還原，並還原安裝器曾修改的 systemd 服務啟用/運作
   狀態（`thermald`、`tlp`、`c640-battery-limit.service` 等）；成功的服務狀態
   記錄會被消耗，若 `systemctl` 動作失敗，該服務記錄會保留在 manifest 中供
   重試，且 rollback 會以非零狀態結束（若服務未恢復請手動確認）。同時移除
   安裝器新增的 `plugdev` 成員資格（安裝前已存在的成員資格會被保留）。

   Rollback 僅還原清單中已記錄的檔案備份。非 force 重裝會保留已記錄的備份，
   因此 rollback 還原該目標首次被追蹤時記錄的版本。**例外：**在重新修補已變更的檔案前
   （例如 `alsa-ucm-conf` 或其他套件升級後的 audio UCM/PCM 檔案或 symlink 目標、
   或套件/使用者已取代檔案），安裝器會刷新該備份（force-refresh），rollback
   改為還原刷新後較新的套件版本，而非首次安裝前的原始檔；對共享檔案而言，
   最後擁有者還原的就是該已記錄／刷新後的基線。Rollback 僅涵蓋已記錄的
   目標與服務狀態；成功的服務狀態記錄會被消耗，若 `systemctl` 動作失敗，
   該服務記錄會保留在 manifest 中供重試，且 rollback 會以非零狀態結束
   （若服務未恢復請手動確認）。它並非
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

部分檔案在元件間共用，並透過 manifest 的 `components` 擁有者清單參照計數：
非最後擁有者的單一模組解除安裝會保留共享檔案（`[KEPT SHARED FILE]`），
只有最後擁有者會還原或移除它。共享檔案、從舊版單一擁有者 manifest 升級、
降級，以及圖形服務／殘留行為，請見下方「共享檔案、升級與降級」。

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

* **僅移除圖形修正**（**見上方一鍵解除安裝中的圖形限制**；rollback 後請依疑難排解第 9 節執行一次最終的成功 bootloader 重新產生與 initramfs 重建，僅在兩者都成功時才重新開機；共用 modprobe conf 在 power 仍為擁有者時會保留，僅在 graphics 為最後擁有者時還原／移除——若 power 之後移除／還原它，請在該之後再次執行重新產生與重建，僅在兩者都成功時才重新開機；Fedora BLS/`grubby` 編輯不在清單中——請依第 9 節僅還原您自己已儲存的變更；已記錄服務狀態的還原、保留的殘留與 fail-fast 重試見下方「圖形服務狀態、殘留與安裝失敗」）：

  ```bash
  bash ./scripts/fix-graphics.sh --uninstall
  ```

## 共享檔案、升級與降級

兩個檔案由不只一個模組部署，並透過 `/var/lib/cros-enablement/install-manifest.json`
中的 manifest `components` 擁有者清單參照計數：

* `/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf` — 由 **audio** 與
  **power** 擁有
* `/etc/modprobe.d/99-hp-chell-power.conf` — 由 **power** 與 **graphics** 擁有

單一模組解除安裝若不是最後擁有者，會保留共享檔案並記錄
`[KEPT SHARED FILE]`（例如
`[KEPT SHARED FILE] <target>: still owned by <owners> after releasing <component>; leaving file in place.`）。
只有最後一個擁有者的解除安裝才會還原記錄的備份，或在檔案安裝前不存在時將其移除。
結果與順序無關，全自動 `bash ./setup.sh --uninstall` 也只會還原／移除每個共享檔案
一次（其順序先解除 power 再解除 graphics，因此 graphics 為 modprobe conf 的最後
擁有者）。要查看全部擁有者，請檢查 manifest 檔案中該目標記錄的 `components`
清單；`bash ./scripts/backup-restore.sh --list` 只印出舊版的第一個 `component`，
不會列出完整擁有者清單。

最後擁有者還原的基線是該筆記錄所記錄的備份（最初為首次安裝備份），但
force-refresh 重新建立基線會取代已記錄的基線（例如音訊安裝器在套件升級或檔案
被取代後，會刷新 UCM 檔案與 symlink 目標的備份）——因此 rollback 還原的是
刷新後的基線，而非必然是首次安裝前的原始檔。

`scripts/backup-restore.sh` 是較低階的 manifest 工具：
`bash ./scripts/backup-restore.sh --list` 列出記錄與備份，
`bash ./scripts/backup-restore.sh --rollback [COMP]` 還原單一元件
（省略時為 `all`）。如上所述，`--list` 只顯示舊版的第一個 `component`；
共享檔案的全部擁有者請查 manifest 的 `components` 欄位。

**重複或損壞的記錄不會自動合併**：同一目標出現兩筆有效記錄屬於損壞狀態。
目標查詢、驗證與寫入器會拒絕同一目標的重複記錄；
`bash ./scripts/backup-restore.sh --list` 仍會列出重複記錄而非拒絕。rollback
選取該重複目標時，會保留所有重複副本、讓該次 rollback 失敗，並在本次選取的
副本上寫入 `_rollback_quarantine` 標記（單一模組 rollback 只標記該元件選取的
副本；其他副本在各自 rollback 前不受影響；漂移的記錄也會以相同方式隔離）。
若共享擁有權之前的 manifest 含有重複的共享檔案記錄，
請手動修復——先備份 manifest，只保留一筆具有預期 `components` 擁有者與基線
的有效記錄、移除重複項，修復完成後才依 rollback 訊息移除
`_rollback_quarantine` 與 `_canonical_key`——再重試；不要期待系統自動分組或合併。

非空的 `components` 擁有者清單必須以舊版 `component` 欄位開頭；`components`
未提供或 `[]` 仍與舊版相容。首位擁有者與 `component` 矛盾的記錄屬於格式錯誤／
損壞狀態：驗證、讀取器、寫入器與全域服務／群組／移除預檢都會拒絕
（`backup-restore.sh --list` 仍會像其他損壞記錄一樣列出它），rollback 會逐筆
隔離（依舊版 `component` 或 `all` 歸屬，或原樣保留且不讓不相關元件的 rollback
失敗），manifest 證據解析則退回舊版 `component`，不信任矛盾清單。請手動修復，
將 `components[0]` 改為等於 `component` 或移除格式錯誤的清單。

Rollback 的 dry-run 預覽為唯讀，並反映真實的逐筆部分 rollback 政策：結構性
manifest 損壞保留致命的「不修改任何檔案即失敗」警告；格式錯誤的逐筆欄位（例如
無效的 `was_existing`、無效的 `_canonical_key`，或建立檔案卻帶備份路徑）會逐筆
回報歸屬／部分 rollback，格式錯誤的服務記錄會逐筆回報歸屬／部分 rollback，
群組則以中性措辭說明不受處理。其他有效記錄在真實執行時仍可能被處理並持久化；
若預覽無法判定結果，會明確標示結果未知，而不會承諾不變更檔案；預覽本身永不
修改任何內容。

### 從舊版共享擁有權之前升級

共享擁有權之前寫入的 manifest 只在 `component` 列出單一擁有者，即使兩個模組
都部署過共享檔案，也沒有 `components` 清單。在任何單一模組解除安裝之前，請先
確實（不要加 `--dry-run`）重跑每個先前安裝過的共享部署模組安裝器：

```bash
bash ./setup.sh --audio
bash ./setup.sh --power
bash ./scripts/fix-graphics.sh   # 或等效的 bash ./setup.sh --graphics
```

只執行您已安裝的模組；`--dry-run` 不登記任何內容。真正重跑會在 `components`
登記共享記錄的共同擁有者，且不更動該記錄已記錄的基線備份（共享記錄的共同擁有者
登記為非 force）。然而音訊重跑仍可能對已變更的 UCM／PCM 或 symlink 目標
force-refresh 其基線——見上方「一鍵全自動解除安裝」中的 force-refresh 說明——
因此 rollback 會還原該刷新後的基線，而非原始檔。僅由舊版記錄的擁有者單獨重跑
（擁有權中立）會讓記錄維持舊版單一擁有者形狀（不會加入 `components`），因此仍必須重跑
對方安裝器，且在對方完成登記前，惰性補上共同擁有者的後備機制仍然有效。
rollback 遇到舊版共享記錄時，會依 manifest 中對方模組的其他證據（其他記錄、
服務或群組）惰性補上共同擁有者，並記錄 `[MATERIALIZED CO-OWNER]`；它仍會要求
您事後重跑對方安裝器確認擁有權。全自動 `bash ./setup.sh --uninstall` 不需要此調和。

### 降級

降級到舊版 checkout 前，請先用**新版**程式碼執行全自動
`bash ./setup.sh --uninstall`。舊版只讀第一個擁有者（`component`）：只有由該第一／
舊版記錄擁有者執行的單一模組解除安裝，才會破壞性地移除／還原仍由其他模組擁有的
共享檔案——非第一擁有者的解除安裝在舊版配對邏輯下對該記錄為無操作——且舊版
`manifest_add_entry` 只會替換（而非合併）其寫入的任何記錄（例如 force-refresh／
直接新增路徑），該處會遺失共同擁有者與基線備份；一般非 force 重跑則因舊版 aware
early-return 而保留記錄。若已在裝有模組的狀態下降級，請回到新版在那邊執行全自動
解除安裝；舊版程式碼僅全自動（`all`）解除安裝是安全的最終狀態。

### 圖形服務狀態、殘留與安裝失敗

圖形解除安裝會 rollback 清單中已記錄的檔案（GRUB `nomodeset` 編輯、共用 modprobe
conf 與已記錄的 CDCLK 腳本／服務），並透過 manifest 服務階段還原已記錄的
systemd 服務狀態（`was_enabled`/`was_active`），包含 `chell-cdclk-fix.service`。
已記錄的既有 unit 原始檔、有效且已記錄的服務狀態基線、受 marker 保護的已還原
原始檔／舊版殘留、共享／其他擁有者記錄或追蹤狀態未知的情況都不會直接
teardown；直接停用／停止僅用於兩種情況：(1) 舊版 manifest 有已確認由安裝器建立
的單一擁有者 unit 檔案（`was_existing: false`）但沒有符合的服務記錄——rollback
消耗檔案記錄前會分開呼叫 `systemctl disable` 與 `systemctl stop`（若嚴格查詢已
確認 disabled／absent 且 inactive／absent 則不呼叫），並以嚴格查詢確認其為
disabled／absent 且 inactive／absent 才算成功（失敗、狀態未知，或服務／記錄
格式錯誤、重複、不明確時，會保留檔案、記錄與 marker 並以非零狀態結束）；
(2) 真正的舊版殘留（無 manifest、未記錄、不在既有 marker 中）在 fallback 移除前
使用相同的確認式 teardown，無法確認時不刪除檔案並失敗。manifest 仍存在時，
未記錄的腳本或 unit 檔案會像已記錄的殘留一樣保留（可能為已還原的原始檔）；
重複執行 `--uninstall` 為冪等。pending marker 更新會先寫入同目錄的唯一暫存檔、
設定 0644，成功後才以原子 rename 覆蓋 marker；寫入或替換失敗／中斷會保留先前
marker，非一般檔案或 symlink 的 marker 路徑會在 rollback 前被拒絕。失敗的嘗試會保留
pending-uninstall marker（`/var/lib/cros-enablement/graphics-uninstall-pending`），
讓重試時保留已還原的原始檔。若 manifest 遺失，非空的 marker 會持續保護這些
檔案，即使多次執行解除安裝也不會清除。由於 marker 無法證明還原已完成，
每次重試都會以非零狀態結束。請先復原 manifest 再重試。

兩種舊版清理流程都會先檢查 systemd 管理器實際使用的 `UnitPath`、
unit 的 `FragmentPath` 和標準 unit 目錄。若有同名 unit 或無法完成
檢查，解除安裝會保留服務狀態與檔案。請先確認原始服務設定並復原其基線記錄，
再重試。已追蹤的 CDCLK 服務若停用或停止失敗，也會保留 unit 與執行腳本。
若 rollback 後仍有檔案由 graphics 持有（例如 symlink 指向允許範圍外），
或最後的 `systemctl daemon-reload` 失敗，圖形解除安裝會回報錯誤。請先修正
路徑或 systemd 錯誤，再執行 `bash ./scripts/fix-graphics.sh --uninstall`。
若共用檔案只剩其他元件持有，則視為成功釋放。

`bash ./scripts/fix-graphics.sh` 在沒有已驗證的服務狀態基線時拒絕啟用
`chell-cdclk-fix.service`：它會在寫入 unit 後執行 `systemctl daemon-reload`、
擷取 unit 先前狀態，並在呼叫 `systemctl enable` 前確認 install manifest 中
存在可用且符合的服務狀態記錄。安裝程式會在寫入腳本與 unit 前先檢查新基線，
只接受 `enabled`、`disabled` 或確認不存在。布林值無法還原 `enabled-runtime`
等其他狀態，因此會拒絕擷取，既有記錄保持不變。以下情況會 fail-fast：reload 失敗；
`manifest_add_service` 失敗——例如 manifest 全域驗證拒絕不相關的格式錯誤
`components` 記錄、存在符合但格式錯誤或重複的服務記錄、systemctl 查詢狀態無法
判定，或服務記錄寫入失敗（會記錄
`Could not record chell-cdclk-fix.service state in the install manifest ...`；
manifest 無法讀取時則可能在更早的 manifest 存取階段以不同的錯誤中止）；擷取後
檢查發現符合的記錄缺失或不可用；或 `systemctl enable` 失敗／看不到已安裝的 unit
（`Failed to enable chell-cdclk-fix.service ...`）。reload 與 enable 失敗時的
`systemctl` stderr 都會保留。腳本會以非零狀態結束且不印出成功訊息。這是刻意的
應用層政策，而非 systemd 全域的交易式保證：安裝器不會在沒有已儲存基線時呼叫
`systemctl enable`，讓 rollback 能還原先前的狀態；但失敗的 `systemctl enable`
可能已部分變更啟用狀態；重跑會保留首次儲存的基線並安全重試。在腳本／unit 檔案
寫入後才發生的失敗（reload、服務狀態擷取、記錄驗證或啟用）會使它們保持已記錄，
因此先一般重跑即為正常復原方式；在寫入前的預檢失敗則不會。請修正上方回報的
manifest／unit／systemd 錯誤後重跑 `bash ./scripts/fix-graphics.sh`（一般重跑會
在 unit 檔案、服務狀態記錄或啟用狀態缺少時重新進入服務步驟）或
`bash ./scripts/fix-graphics.sh --install-service`。離線／chroot 環境情況不一：
狀態查詢或 `daemon-reload` 可能不可用，因此擷取通常會快速失敗，但經由檔案系統的
啟用仍可能依環境而成功；安裝器會中止，而不會在沒有已擷取基線時啟用，請於首次
開機且 systemd 正常運作後完成服務步驟，且在安裝器記錄基線前不要手動啟用該
unit。#42 硬體閘門仍適用於圖形安裝路徑（不適用於 `--uninstall` 或執行期
`--cycle-dpms*` 路徑）；若要覆寫它，必須明確使用 `--allow-unverified` 旗標或
`CROS_ENABLEMENT_ALLOW_UNVERIFIED=1`。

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
    **解除安裝後之狀態還原**：`/usr/local/bin/c640-ec-control` 仍存在時，
    解除安裝會以盡力方式執行 `battery-full`（標準 100% 完整充電）與
    `fan-auto`（自動風扇溫控）；`fan-auto` 另需 `ectool`。之後請以
    `./scripts/c640-ec-control.sh status` 確認（已安裝的副本可能已遭移除）。`plugdev` 群組本身不會被移除（其他元件或
    系統套件可能仍依賴它），僅移除安裝時記錄的使用者（即呼叫者）的成員資格，
    且僅限安裝器新增者（安裝前已存在的會保留），並且
    `/etc/udev/rules.d/` 沒有其他規則仍引用 `GROUP="plugdev"` 時才移除。
    `/dev/cros_ec` 會維持 `0660` 權限直到裝置重新插拔或重新開機。
