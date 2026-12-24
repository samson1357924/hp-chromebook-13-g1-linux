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

`--list` 在 `components` 非空時，會列出完整擁有者清單及舊版 `component`；`components` 未提供或為 `[]` 的舊版記錄仍可列出，並以舊版 `component` 作為唯一擁有者。首位擁有者與 `component` 不同時會標示為不可信，因 rollback 歸屬依據舊版欄位。`components` 若不是由非空字串組成的清單，`--list` 會失敗且不輸出部分結果。`--list` 的輸出是供人閱讀的診斷資訊，不是機器可讀格式；以 manifest JSON 為準。共享檔案詳見下方「共享檔案、升級與降級」。

請以一般使用者執行解除安裝（腳本內部會使用 `sudo`），或從與安裝時相同
的帳號執行 `sudo bash setup.sh --uninstall`。腳本透過 `get_real_user()`
解析呼叫者，優先採用 `SUDO_USER`，但當其為 `root` 時會忽略，因此從您的
帳號執行 `sudo -i` 仍算您本人。在以 `root` 執行且未設定 `SUDO_USER`
的 shell（例如 `su -` 或主控台 root）中，呼叫者為 `root`：使用者
session 區塊仍會以 `root` 執行（而非略過），且 `root` 不會被移除
`plugdev` 成員資格（成員資格保留）。

---

## 清單損壞或還原中斷時的復原

若 rollback 回報 manifest 損壞或無法讀取，請先停止其他安裝與解除安裝程序，
保存 `/var/lib/cros-enablement/install-manifest.json` 和整個備份目錄的副本。
請從可信副本還原 manifest，或根據已驗證的記錄修復後再重試解除安裝。JSON
格式正確並不代表記錄及擁有權正確。刪除 manifest 會放棄其已記錄檔案及服務的
自動還原能力，並不會還原這些項目。預設備份仍保留於
`/var/backups/cros-enablement/<timestamp><target>`，請檢查並驗證後手動復原。
若安裝時使用自訂路徑，請使用當時設定的 manifest 與備份目錄。

系統還原需取代既有項目，且備份或既有項目任一為目錄時，需要 C 函式庫、
Linux 核心及目標檔案系統支援 `renameat2` 的 `RENAME_EXCHANGE`。若無法交換
或交換失敗，rollback 會回報錯誤並保留 manifest 記錄供重試。請檢查目標，
必要時手動還原。有一種組合刻意不做交換：目錄備份要取代既有的非目錄項目
（一般檔案、symlink 或其他非目錄項目）時會回報衝突，該項目保持不變且
記錄保留。移除衝突項目後重新執行解除安裝即可還原目錄；若改用交換，
被取代的項目會被刪除，記錄也會被消耗，重試便無從進行。

系統還原中斷時，目標的父目錄可能留下 `.rollback-*` 目錄。重試時只會清除
可安全識別、私有、未使用且帶有建置標記的該目標暫存目錄，且父目錄必須由執行
還原的使用者擁有，群組及其他人不得寫入。無標記或狀態不明的
暫存目錄會刻意保留：不論中斷發生在交換之前或之後，都可能含有被替換的資料。
移動或移除前請停止並行操作並檢查內容。切勿直接清除所有符合名稱的目錄。

## 一鍵全自動解除安裝

在專案目錄下執行：

```bash
bash setup.sh --uninstall
```

移除項目：（此順序非執行順序）

1. 移除音訊 AVS 設定（`/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf`、`50-disable-suspend.conf` 與 `/usr/share/alsa/ucm2/conf.d/avs_*` fallback symlink；PCM 索引修補會經由清單 rollback，頂層 `/usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` 的 SSM4567 BootSequence `255` -> `191` 修補亦同）。 舊版覆寫、混音器狀態及預設輸出請見下方「音訊還原」。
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
   （例如 `alsa-ucm-conf` 或其他套件升級後的 audio UCM/PCM 檔案，含 SSM4567 頂層 BootSequence conf，或 symlink 目標、
   或套件/使用者已取代檔案），安裝器會刷新該備份（force-refresh），rollback
   改為還原刷新後較新的套件版本，而非首次安裝前的原始檔。對 SSM4567
   頂層 BootSequence conf 而言，若外部更新直接提供原生 `191`（含透過
   `bootsequence_pkg_id` manifest 套件來源追蹤偵測到的 byte-identical 升級）
   且重跑 `--install`，也會刷新基線以便 `--uninstall` 保留新檔。
   `ssm4567_bootsequence_pkg_matches_shipped`（`dpkg md5sums`/`rpm -Vf`/
   `pacman -Qkk`）逐檔三態 shipped-content 驗證同時適用於缺乏
   `bootsequence_pkg_id` 的舊版 pre-provenance manifest 紀錄與套件版本變更
   `rec_pkg != cur_pkg`，因此僅升版或保留舊 conffile 不會覆寫既有備份基線；
   若檔案在內容驗證與基線刷新或寫入 provenance 之間發生變更，`expected_fp`
   TOCTOU 防護會中止且不刷新基線或更新 provenance；`force=1` 時原子清除
   `bootsequence_pkg_id`。若 `rec_pkg != cur_pkg` 時 shipped content 不符或
   無法判定、或在 pre-provenance 紀錄上 shipped content 無法判定、或在已追蹤
   ／pre-provenance 紀錄上出現無套件擁有（`cur_pkg_rc=1`）或無法判定擁有者
   （`cur_pkg_rc=2`），安裝器會輸出區分明確的警告、保留既有備份基線與
   provenance，並提醒**切勿直接執行 `--uninstall`**，須先確認檔案來源／套件
   完整性或重裝 `alsa-ucm-conf`（pre-provenance `cur_pkg_rc=0` 且 `ship_rc=1`
   則會靜默補記 `bootsequence_pkg_id = cur_pkg`）。手動／非套件提供的
   byte-identical 檔案無法區分；若未先重跑 `--install` 就直接 `--uninstall`，
   仍會還原先前紀錄的基線；若套件版本與檔案仍與安裝器修補後的原版完全一致，
   重跑為 no-op 並保留原始 `255` 備份；以 `mv -fT` 進行的原子置換不保留
   xattr、ACL 或 hardlink。對共享檔案而言，最後擁有者還原的就是該已記錄／
   刷新後的基線。Rollback 僅涵蓋已記錄的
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
清單；`bash ./scripts/backup-restore.sh --list` 在 `components` 非空時，會列出完整擁有者。首位擁有者與舊版 `component` 不同時會標示為不可信；清單格式錯誤時會中止且不輸出部分結果。

最後擁有者還原的基線是該筆記錄所記錄的備份（最初為首次安裝備份），但
force-refresh 重新建立基線會取代已記錄的基線（例如音訊安裝器在套件升級或檔案
被取代後，會刷新 UCM 檔案與 symlink 目標的備份）——因此 rollback 還原的是
刷新後的基線，而非必然是首次安裝前的原始檔。

`scripts/backup-restore.sh` 是較低階的 manifest 工具：
`bash ./scripts/backup-restore.sh --list` 列出記錄與備份，
`bash ./scripts/backup-restore.sh --rollback [COMP]` 還原單一元件
（省略時為 `all`）。如上所述，`--list` 在 `components` 非空時，會顯示 `components` 擁有者清單；`components` 未提供或為 `[]` 的舊版記錄仍可列出，並以舊版 `component` 作為唯一擁有者。首位擁有者不符時會標示為不可信；清單格式錯誤時會中止且不輸出部分結果。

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
（`backup-restore.sh --list` 會將其標示為不可信，因首位擁有者與舊版欄位不符），rollback 會逐筆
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

## 🔊 音訊還原 (Audio)

`./audio/install-audio.sh --uninstall` 會還原 install manifest 中已追蹤的音訊變更，但有以下限制。install 對音訊使用者狀態的變更（因此也是 uninstall 必須還原的項目）包括：

* **舊版 per-user WirePlumber 覆寫**：install 會先備份、再移除正在呼叫的使用者（real user）遮蔽系統設定的舊版覆寫檔案（`~/.config` 下
  `wireplumber/wireplumber.conf.d/` 的 `50-avs-rules.conf` 與 `50-avs-chell.conf`，或該使用者設定的
  `$XDG_CONFIG_HOME` 對應目錄）。`$XDG_CONFIG_HOME` 僅在能從該使用者的 session 查詢、且位於其家目錄內時才採用。
  確認使用者的 runtime 目錄不存在時，安裝程式會繼續安裝系統設定，保留個人覆寫檔。請登入後重新執行 `--install` 完成遷移。
  只有查詢成功且確認未設定該變數時，才會使用 `~/.config`。若查詢失敗或路徑不符，安裝程式會保留個人覆寫檔、發出警告並回傳非零狀態。uninstall 依記錄的 owner 還原。若備份或 manifest 記錄失敗，該檔案會保留在原處，不會被移除。
  使用者檔案還原支援一般檔案與符號連結。若檔案位置已有目錄，請先檢查內容並將該目錄移至別處再重試。
  還原時會在已驗證的父目錄下使用私有暫存目錄，完成後再一次更名到位。Install 會在移除舊版檔案之前，將基準備份記錄與
  `removed=false` 一併提交，並僅在移除完成且確認檔案已消失後才標示為已移除——因此交易中途的當機或提交失敗絕不會遺失備份的下落。Uninstall
  時，這種未確認的移除會依目前檔案的狀態調和：檔案仍在則保留（含後續編輯）；檔案已消失則從記錄的備份還原（若 install
  前本就不存在則直接丟棄記錄）；檔案已消失但備份不可用時，會明確失敗並保留記錄以供手動復原。
* **ALSA 混音器狀態**：install 在變更任何混音器狀態之前，會同時擷取持久化基準與即時控制項。既有基準必須是非空的一般檔案。若為空檔，請先檢查並移至別處再安裝。持久化的 `/var/lib/alsa/asound.state`
  快照為必要項目；若該檔案在 install 前不存在，記錄會註記此事，uninstall 會移除 `alsactl` 建立的檔案。即時控制項為盡力而為地擷取（`alsactl -f
  <live-snapshot> store`）；若某個 install 週期擷取即時控制項失敗，會為該週期留下「即時擷取不可用」記錄，uninstall 只會回退還原持久化基準——絕不會套用
  install 已變更後的即時控制項，之後的 reinstall 也不能重新擷取。若即時快照與持久化基準都不存在，uninstall 會警告目前沒有原始 ALSA
  基準可重新套用，並讓即時混音器狀態保持不變直到重新開機/登入。
  若沒有即時快照，且已驗證的舊備份是空檔、符號連結或目錄，解除安裝時只會嘗試還原磁碟上的原始項目，跳過混音器重套，回報復原未完成並繼續處理其他檔案。
* **預設 sink pin**：install 在把 SSM4567 sink 釘選為預設輸出之前，會先擷取先前的**已設定（configured）** `wpctl` 預設政策——即
  install 變更任何項目之前持久化的 WirePlumber Audio/Sink 選擇（狀態與 node name，或成功觀察到的 unset
  未設定狀態）——而不是自動優先順序選擇所挑出的實際生效（effective）sink。若無法擷取已設定的預設值（例如 install 時沒有使用中的 PipeWire
  session），SSM4567 pin 會被完全略過，uninstall 也不會僅因這次 install 而更動預設 sink（先前已擷取的預設值仍可能被還原）。

uninstall 會還原 manifest 中已追蹤記錄的項目：

* 系統的 WirePlumber/UCM 設定（包含 SSM4567 頂層 `Hewlett_Packard-Chell-1.0.conf` BootSequence `255` -> `191` 修補，自備份還原；與其他元件共用的檔案，例如與 power 共用的 `50-disable-suspend.conf`，只會由本次 uninstall 釋放並保留在原處）；
* 上述正在呼叫的使用者（real user）被移除的舊版 WirePlumber 覆寫（install 確實移除時，依記錄的 owner 還原；若 install 無法移除，uninstall 會保留目前的檔案，而非以記錄的備份覆寫；見下方舊版覆寫限制）；
* install 前的 ALSA 狀態：若有，優先重新套用 install 前擷取的即時混音器快照（但若該週期的即時擷取已記錄為不可用，則改用持久化基準，殘留的即時快照永遠不會被套用），否則套用持久化的 `/var/lib/alsa/asound.state` 基準（若 install 前該檔案不存在且未擷取到即時快照，則移除 `alsactl` 建立的檔案）；以及
* 先前的 `wpctl` **已設定（configured）** 預設政策——前提是它已被擷取：已設定的 sink 僅在其 node name 能唯一解析時才會再次釘選；擷取到的 unset 政策則以 `wpctl clear-default 0`（Audio/Sink 的 Settings 索引，絕不用 bare 形式）清除 install 的 pin，且目前已設定的 sink 不必仍存在。還原前，uninstall 會在每個 sidecar 擁有者的 session 中重啟 PipeWire/WirePlumber（細節見下方 `wpctl` 限制）。每位已記錄覆寫檔案的擁有者，在備份目錄中都有 `audio-restart-<user>.pending` 標記；只有該使用者重啟成功或確認其 runtime 目錄不存在後才會清除。正常的重啟標記是空目錄。若該處為檔案、符號連結或非空目錄，請由管理員檢查並移至別處，再以 root 身分於原處重建空目錄，然後重試 `--uninstall`。若已有 wpctl 快照，即使標記已清除，仍需該使用者登入後重試才能完成還原。重啟失敗或無法解析擁有者時會保留標記及該使用者的 wpctl 快照，延後還原其預設政策，並回報復原未完成；修復 session 或帳號查詢後重新執行 `--uninstall`。friendly description 永遠不作為身分依據。舊版 sidecar 若帶有名稱，僅依 node name 還原；僅含 id 的舊版 sidecar 會 fail-closed（永遠不重用儲存的 session-scoped id），並保留以供手動復原（手動釘選：`wpctl set-default <live-node-id>`；清除已設定的 Audio/Sink 預設值：`wpctl clear-default 0`）。

限制與盡力而為的還原步驟：

* **舊版覆寫（install 時的遷移範圍）**：僅遷移正在呼叫的使用者的家目錄；uninstall 依記錄的
  owner（不限由誰執行）還原已追蹤的舊版記錄；其他使用者未追蹤的檔案不會被觸碰，如有需要請手動移除。（若偵測不到非 root 的 real user，則完全略過舊版清理。）若 install
  無法移除舊版覆寫（備份期間變更或移除失敗），記錄會停留在未確認狀態（`removed=false`，在嘗試移除之前已與基準備份一併提交），uninstall
  會依目前檔案的狀態調和：檔案仍在則保留，不以記錄的備份覆寫，後續編輯因此得以保留；檔案已消失則從記錄的備份還原（若 install
  前本就不存在則直接丟棄記錄）；檔案已消失但備份不可用時，會以非零狀態失敗並保留記錄以供手動復原——請先還原你的檔案副本，再重新執行 uninstall。若其他元件仍共同擁有該記錄，本次
  uninstall 只釋放自己的份額，由最後一個擁有者執行調和。
* **即時 ALSA reload**：uninstall 會以 `alsactl -I -f <file> restore`（no-init-fallback：重新載入失敗絕不會初始化卡片）把
  install 前的狀態套用到執行中的卡片，優先使用 install 前擷取的即時快照，否則使用還原後的持久化檔案。即時擷取為盡力而為：若 install 時擷取失敗，會為該 install
  週期保留「即時擷取不可用」記錄，uninstall 只會還原持久化基準（install 後殘留的即時快照永遠不會被套用，reinstall
  也不會重新擷取已被變更的即時控制項），從未存入該檔案且未被擷取的即時控制項將無法復原。當原始即時擷取不可用且持久化基準也不存在時，uninstall 會明確警告沒有原始 ALSA
  基準可重新套用（該警告即表示 install 捨棄的內容已不可復原），並讓即時混音器狀態保持不變直到重新開機/登入。重新載入失敗會被回報為失敗（不是 init fallback），並透過
  pending-reapply 標記保持待重試；還原後的持久化檔案（若有還原）也會在下次開機/登入時生效。該標記會在任何 rollback
  執行前寫入並同步。再次使用復原檔案時，安裝與解除安裝程式會重新檢查同步結果。這些檢查無法保證斷電後能完整復原。若發生儲存裝置錯誤，請先與可信原檔比對後再重試。若標記無法寫入（例如備份目錄不可寫），uninstall 會在還原任何記錄之前中止，manifest 記錄保持完整——請修正備份目錄權限後重新執行 `--uninstall`。若
  manifest 損壞且無法從可歸屬的音訊記錄或已擷取的即時快照證明 `asound.state` 的擁有權，不會寫入標記，混音器也不會被觸碰：請修復 install manifest 後重新執行
  `--uninstall`；修復後不會從目前（install 後）狀態重新載入任何內容。若 uninstall 被延後（另一筆記錄失敗或共用擁有者仍持有記錄），標記會保留，重新執行
  uninstall——在其他記錄修復後、或最後一個擁有者還原時——即可完成重新套用。若持久化檔案在 install 前不存在且未擷取到即時快照，即時混音器狀態在重新開機前不會改變。
* **即時 `wpctl` 還原需要使用中的 session**：還原的是 install 前的**已設定（configured）**預設政策（持久化的 WirePlumber
  政策），不是自動優先順序挑出的實際生效 sink。還原前，uninstall 會在每個持有待還原 `wpctl` sidecar 的擁有者各自的 session 中重啟
  PipeWire/WirePlumber（sidecar 擁有者名稱不合法者會被略過並發出警告，不會為此觸碰任何其他使用者的 session）；當音訊 manifest
  記錄也一併還原時，正在呼叫者的 session 也會重啟——若該使用者已是 sidecar 擁有者則只重啟一次。重啟只會在他自己的 session 中執行，絕不會以呼叫者的 session
  代替其他擁有者，之後還原流程還會短暫等候各擁有者的 session 回應再進行解析。已設定的 sink 僅在其 node name
  能唯一解析時才會還原；若它已不存在或有歧義，該步驟會失敗、目前的預設值保持不變，快照會保留以供重試/手動復原（請登入後重新執行 `./audio/install-audio.sh
  --uninstall`）。若 install 前未設定任何預設值，uninstall 會以 `wpctl clear-default 0`（Audio/Sink 的 Settings
  索引，絕不用 bare clear 清除所有種類）清除 install 的 pin，且目前已設定的 sink 不必仍存在；session 無法使用或 Settings 無法解析時仍會
  fail-closed 並保留快照。舊版具名 sidecar 依 node name 還原；僅含 id 的舊版 sidecar 會附手動復原說明並 fail-closed——永遠不重用儲存的
  session-scoped id，friendly description 也永遠不作為身分依據。若 manifest rollback 本身失敗，ALSA/`wpctl`
  還原會延後到重新執行成功為止。已設定的 `node.name` 可能內嵌會跨 session 變化的卡片索引（在 Chell 級硬體上觀察到 `.7` 與 `.22`），因此即使 sink
  本身未變，已設定的 sink 也可能在 uninstall 時無法唯一解析——此時該還原會 fail-closed 並保留快照（上述 unset 依索引清除的路徑不受卡片索引影響）。
* **擁有權（簡述）**：還原的檔案會保留原始 owner/group，包括非主要群組與刻意設定的 root 擁有權（檔案本身的模式則透過備份保留）。只有管理員能寫入備份目錄及其暫存目錄，因此一般使用者無法替換目錄項目。
  所有新備份都放在 root 擁有、模式為 `0700` 的時間戳目錄中。原使用者無法修改備份內容，
  而 `cp -a` 仍會保留原檔的擁有者、群組與模式供還原。移除前，安裝程式以 root 讀取備份摘要，
  再以工作階段使用者的身分比對現有覆寫檔。若該使用者無法讀取驗證所需的安全性屬性，會保留原檔並回報遷移未完成。
  每筆新記錄會儲存其來源祖先目錄的 `uid`/`gid`/`mode`
  中繼資料，還原時重新建立的父目錄會取得記錄中的 owner、group 與模式；已存在的父目錄不會被觸碰。在此中繼資料存在之前寫入的舊版記錄，重新建立父目錄時回退使用備份對應項的
  owner（模式不還原）。
* **升級舊版備份**。若舊備份仍開放原使用者修改，或上層目錄不安全，重新安裝與還原會拒絕使用。
  建立備份目錄無法證明舊備份未被竄改。請先停止其他寫入，與可信原檔比對內容，
  確認備份根目錄和專用時間戳目錄都是 root 擁有的實體目錄，且路徑各層不允許其他使用者改寫。
  僅對該時間戳目錄執行 `sudo chmod 0700 -- /path/to/timestamp` 再重試。
  保留備份項目的原始擁有權。若無法驗證路徑或內容，請從可信媒體復原備份。
* **音訊命令列工具的存取權限**。執行帳號需要備份目錄的讀取及搜尋權限，且必須能逐層進入上層目錄，才能列出復原檔。
  安裝和解除安裝時，工具會透過 sudo 鎖定專用的 `.audio.lock` 檔案（權限為 `0600`）。
  鎖定程序使用 `sudo -n`，若 sudo 需要密碼，請先在同一終端機執行 `sudo -v` 完成驗證。
  若目錄由 root 擁有且權限為 `0700`，請以 root 執行，或請管理員授予執行帳號讀取及搜尋權限。
  寫入權限應限於管理員，工具不會自行放寬既有權限。
* **範圍失敗即失敗**：若某筆可歸屬的使用者範圍記錄的家目錄已移動（或 NSS 範圍不再相符），該元件的 uninstall 會回報失敗（非零）、保留記錄，且不會宣稱成功——請修正範圍/NSS 後重新執行 uninstall。
* **備份**：有記錄的備份存放在備份目錄下（預設 `/var/backups/cros-enablement`；覆寫：`CROS_ENABLEMENT_BACKUP_DIR`——必須與
  install 時使用的值相同，否則記錄的路徑會被拒絕），uninstall 只會從該目錄下的備份還原。使用 sudo 時，備份目錄及所有上層目錄皆須由 root 擁有，且群組與其他人不得有寫入權，因此不可設在一般使用者的家目錄下。若備份被移動或刪除，受影響的記錄會明確失敗（fail loudly），其 manifest
  記錄會被保留以供手動復原；uninstall 不會默默將這些記錄視為成功。擇一處理：（A）把備份檔案放回去：到
  `/var/lib/cros-enablement/install-manifest.json` 找到該目標的記錄，讀取其 `backup_path`。若記錄有 `backup_path`，先以
  `sudo mkdir -p "$(dirname "$backup_path")"` 建立父目錄鏈，再以 `sudo cp -a <your-copy> "$backup_path"`（`cp
  -a` 保留 symlink／模式）把你的副本複製回那個確切的 `backup_path`，然後重新執行 uninstall。若記錄中沒有 `backup_path`（舊版記錄），rollback
  會回退到 glob 並選最舊的 `<backup-dir>/*<target>` 匹配項目，請把副本放到 `<backup-dir>/<timestamp><target>`（沿用同層備份的
  timestamp；先建立父目錄鏈），或改用選項（B）。在共用記錄上重新執行此元件的 uninstall 只會釋放你的元件，最後一個剩餘的 owner
  才會還原（或移除）該檔案；或（B）自行從任何副本還原目標檔案，再編輯 `/var/lib/cros-enablement/install-manifest.json`：編輯前先備份
  `install-manifest.json`，並以 `python3 -m json.tool install-manifest.json > /dev/null` 驗證編輯結果（JSON
  損壞時 rollback 會明確中止並保留 manifest）。若記錄列出多個 `components`，只從 `components` 清單移除你的元件，並把 `component`
  設為第一個剩餘的 owner；只有你是唯一 owner 時才移除整筆記錄。然後重新執行 uninstall。未還原目標檔案就移除記錄（或其中的元件），等同放棄該檔案的
  rollback（已安裝的檔案會保留）。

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

變更上限時，請避免同時編輯 `/etc/default/c640-battery-limit`。安裝器會在
替換檔案前檢查並行編輯，但檢查與替換之間短暫發生的修改仍可能被覆蓋。
若當時有其他編輯作業，請在指令完成後檢查檔案。

!!! note
    EC 解除安裝會還原已追蹤的鍵盤閒置設定檔與使用者服務狀態，
    保留未追蹤的鍵盤檔案。若 EC 檔案路徑超出允許範圍而被略過，
    解除安裝會回報失敗並保留該筆記錄。請檢查提示的路徑與符號連結，
    再執行 `./ec/install-ec.sh --uninstall`。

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

### 復原中斷的鍵盤背光安裝

選用服務要求帳號符合 `^[a-z_][a-z0-9_-]*$`，且家目錄最後一層名稱須與帳號相同。
請以原帳號登入，確認 systemd 使用者管理程式可用後再復原。

檔案標有 `deploy_pending` 代表部署結果尚未確認。若安裝前已有該檔案，或新建的目標仍存在，
解除安裝會保留紀錄，單獨重試無法解決。請先核對目標與原始備份、另存本機修改並排除錯誤，
以相同選項重跑 `./ec/install-ec.sh --enable-kbd-follow-idle`，再執行
`./ec/install-ec.sh --uninstall`。

手動復原前，請停止其他安裝程序並複製 manifest 和備份。逐一確認部署檔案與安裝器版本一致、
既有檔案的原始備份完整、服務所屬帳號與 unit 正確後，才可從對應紀錄移除 `deploy_pending`。
保留所有安裝前狀態欄位。若無法確認，請保留標記。

未追蹤的舊版 unit 會當成既有檔案備份。解除安裝可能還原已啟用的
`kbd-backlight-follow-idle.service`，同時移除新安裝的輔助腳本。
請用 `systemctl --user cat kbd-backlight-follow-idle.service` 檢查 `ExecStart` 路徑。
若腳本不存在，請還原腳本或執行 `systemctl --user disable --now kbd-backlight-follow-idle.service`。
