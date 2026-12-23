<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD029 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🛠️ 疑難排解與常見陷阱 FAQ (Troubleshooting & Pitfall Guide)

> **首次安裝**：若 USB 安裝程式顯示黑畫面，請見 [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md)
> ——必須選擇 **Ubuntu (safe graphics)**，或透過 GRUB `e` 加入 `nomodeset`。

本文整理了在 **HP Chromebook 13 G1 (Google `chell`)** 安裝與使用 Linux 時
最常遇到的問題與根本解決之道。

---

## Manifest 損壞或還原中斷

修復前請停止其他安裝程序，並保留 manifest 與備份目錄的副本。manifest 損壞
會阻礙可靠的自動還原。刪除它會放棄已記錄的還原能力。備份仍保留於設定的
備份目錄（預設為 `/var/backups/cros-enablement/<timestamp><target>`）。
請還原可信的 manifest，或驗證記錄與備份後手動復原。系統還原要取代既有項目，
且備份或既有項目任一為目錄時，需要支援 `renameat2`／`RENAME_EXCHANGE`；
例外是目錄備份取代既有非目錄項目，這是會回報的衝突，該項目與其 manifest
記錄都會保留，直到移除衝突項目並重新執行解除安裝為止。
中斷後留下的 `.rollback-*` 暫存目錄可能含有被替換的資料，移除前請先檢查。
自動回收中斷的已標記建置僅會在由還原使用者擁有且群組與其他人不得寫入的可信父目錄中進行；未標記或身分不明的暫存目錄會保留供檢查。完整步驟見
[清單損壞或還原中斷時的復原](UNINSTALL.md)。

## 🖥️ 顯示與螢幕問題 (Graphics & Display)

### 1. 安裝時選「Try or Install Ubuntu」黑畫面卡在 logo
* **根本原因**：`i915` KMS 與 chell 的 GOP/VBT 在 kernel 7.0 上不相容。
* **解決方法**：使用 **`Ubuntu (safe graphics)`**，或編輯 GRUB `linux` 行加入 `nomodeset`，再按 `Ctrl+x` 開機。詳見 [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md)。

### 2. 安裝後仍使用 simpledrm，無 i915 硬體加速 (`lsmod | grep i915` 無輸出)
* **根本原因**：安裝程式將 `nomodeset` 殘留在 `/etc/default/grub`（`quiet splash nomodeset`）。
* **解決方法**：執行本專案腳本。

  ```bash
  bash ./scripts/fix-graphics.sh
  ```

**僅限 Debian/Ubuntu 手動範例**（不會安裝 modprobe conf——見第 11 節）：
請先備份 `/etc/default/grub`，並在第一個失敗時中止整串指令。

```bash
backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)" &&
  [ ! -e "$backup" ] &&
  sudo cp -a /etc/default/grub "$backup" &&
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub &&
  sudo update-grub &&
  sudo update-initramfs -u
```

**Fedora BLS 範例**：請先儲存變更前的參數（非空基線與各 kernel 記錄永不覆寫；見第 9 節）；若無法儲存任何已驗證的變更前記錄，則跳過修復。此修復僅改變一個明確的條目（目前的預設 kernel），所以 kernel 更新後請重新套用。

```bash
if sudo install -d -m 700 /var/backups/chell &&
   sudo sh -c '[ -s /var/backups/chell/grubby-before.txt ] ||
     { grubby --info=ALL > /var/backups/chell/grubby-before.txt.tmp &&
       [ -s /var/backups/chell/grubby-before.txt.tmp ] &&
       mv /var/backups/chell/grubby-before.txt.tmp /var/backups/chell/grubby-before.txt; }'; then
  kernel="$(sudo grubby --default-kernel)"
  info="$(sudo grubby --info="$kernel" 2>/dev/null)"
  cur_args="$(printf '%s\n' "$info" | sed -n 's/^args=//p')"
  record="/var/backups/chell/grubby-before.d/$(basename "$kernel").txt"
  in_baseline="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { print "yes"; exit } }
  ' /var/backups/chell/grubby-before.txt)"
  baseline_args="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { for (j = 1; j <= n; j++) if (lines[j] ~ /^args=/) { print substr(lines[j], 6); exit } } }
  ' /var/backups/chell/grubby-before.txt)"
  if [ -z "$kernel" ] || ! sudo test -e "$kernel" || [ -z "$info" ]; then
    echo "STOP: cannot resolve the default kernel entry - nothing changed." >&2
    false
  elif ! printf '%s\n' "$info" | grep -qE '^args='; then
    echo "STOP: cannot read the args line for $kernel - nothing changed." >&2
    false
  elif ! printf '%s\n' "$cur_args" | grep -qw nomodeset; then
    if sudo test -e "$record" ||
       printf '%s\n' "$baseline_args" | grep -qw nomodeset; then
      echo "nomodeset is already removed from $kernel - the initramfs rebuild may still be pending; rerunning it."
      sudo dracut --regenerate-all --force
    else
      echo "nomodeset is not set on $kernel - nothing to do."
    fi
  elif [ -n "$in_baseline" ] && [ "$baseline_args" != "$cur_args" ]; then
    echo "STOP: saved baseline args for $kernel differ from the current entry - reconcile by hand before retrying." >&2
    false
  elif [ -n "$in_baseline" ] ||
    { sudo install -d -m 700 /var/backups/chell/grubby-before.d &&
      { sudo test -e "$record" ||
        { printf '%s\n' "$info" | sudo tee "$record.tmp" >/dev/null &&
          sudo test -s "$record.tmp" &&
          sudo mv -n "$record.tmp" "$record"; }; } &&
      sudo test -s "$record" &&
      sudo grep -qxF "kernel=\"$kernel\"" "$record" &&
      [ "$(sudo sed -n 's/^args=//p' "$record")" = "$cur_args" ]; }; then
    sudo grubby --update-kernel="$kernel" --remove-args="nomodeset" &&
      info="$(sudo grubby --info="$kernel")" &&
      printf '%s\n' "$info" | grep -E '^kernel=' &&
      args_line="$(printf '%s\n' "$info" | grep -E '^args=')" &&
      printf '%s\n' "$args_line" &&
      ! printf '%s\n' "$args_line" | grep -qw nomodeset &&
      sudo dracut --regenerate-all --force
  else
    echo "STOP: no verified pre-edit record for $kernel - kernel arguments unchanged." >&2
    echo "If $record exists, inspect it and /var/backups/chell/grubby-before.txt; reconcile by hand before retrying." >&2
    false
  fi
else
  echo "Baseline was not saved - aborting without changing kernel arguments." >&2
  false
fi
```

此腳本僅在 `nomodeset` 分支中，先寫入共用 modprobe conf（modprobe 部署或依賴登記失敗會在編輯 GRUB 前中止），再嘗試 Debian/Arch GRUB 重新產生與 Debian initramfs 更新，兩者皆容忍失敗（`|| true`）——因此執行腳本或手動編輯後，請先安裝／還原所有檔案，再執行**一次**最終的成功重新產生與 initramfs 重建、驗證實際啟動條目，僅在兩者都成功時才重新開機（openSUSE、Arch、NixOS 與 systemd-boot 的完整指令見下方第 9 節標準程序）。重新開機後，請驗證 `cat /proc/cmdline` 中已無 `nomodeset`，且 `lsmod | grep i915` 顯示 `i915`。若 Fedora 區塊輸出 `STOP`，表示它無法證明變更前狀態——請勿編輯 kernel 參數；請檢查記錄與基線並手動核對。

### 3. `xrandr` 只顯示 `None-1`／`simpledrm`／無背光
* **先檢查**：確認主要驅動確為 `i915` 且背光裝置存在：`lsmod | grep i915`、`readlink /sys/class/drm/card*/device/driver`、`ls /sys/class/backlight/`。
* **解決方法**：與第 2 節相同——啟用 `i915` 後，`ls /sys/class/backlight/` 應出現背光裝置。
* **注意事項**：`xrandr` 只反映 X11／XWayland 輸出——在 Wayland session 下它只顯示 XWayland，因此該處只見 `None-1` 只是 X11 範圍的症狀，不能證明 Wayland 合成器沒有顯示；請以上方驅動／背光檢查為準。

### 3.1 開機時 i915 驅動已載入，但面板全黑畫面（CDCLK 337.5MHz FIFO Underrun 陷阱）
* **症狀**：螢幕背光已亮，`lsmod | grep i915` 正常，SSH、GDM3 登入器與 GNOME Wayland 背景皆正常，但實體面板（3200x1800@60Hz）全黑無畫面。`dmesg` 顯示 `[drm] *ERROR* CPU pipe A FIFO underrun`。
* **根本原因**：MrChromebox UEFI GOP 韌體開機時將 CDCLK 設定於 337.5 MHz。Linux `i915` 驅動開機時採用 fastboot 無縫接管，未在初始階段觸發完整 Modeset 重算時鐘。由於 3200x1800@60Hz 螢幕像素時鐘需 361.31 MHz（> 337.5 MHz），導致開機瞬間顯示管線 FIFO 欠載（underrun）而無法輸出畫面。
* **解決方法**：
  ```bash
  # 線上即時復原（發送 DPMS 訊號觸發 Modeset 重算時鐘至 450 MHz）
  bash ./scripts/fix-graphics.sh --cycle-dpms

  # 一鍵持久化設定（安裝開機自動修復服務 + 配置 i915 參數）
  sudo bash ./scripts/fix-graphics.sh
  ```
* **深度剖析**：詳見 [docs/zh-TW/deep-dive/i915-graphics-cdclk.md](deep-dive/i915-graphics-cdclk.md)。

---

## 🔊 音效問題 (Audio: AVS SSM4567 / NAU8825 / DMIC)

### 4. 系統音效無聲 — 只剩 `Dummy Output`（kernel >= 6.16 的 UCM PCM 索引錯配）

* **檢查**：`wpctl status` 的 Sinks 只剩 `Dummy Output`（沒有 `* Built-in Speakers (SSM4567)`）；`pw-dump` 顯示每張 AVS 卡只有 `{off, pro-audio}`、作用中 profile 為 `off`；`aplay -D hw:SSM4567,1 ...` 以 ENOENT 失敗（此 ENOENT 在修復前後都會出現，因為 kernel >= 6.16 只暴露 device `0`，所以不能作為判別；請改看 `wpctl status` 與 UCM 的 `grep hw:\\${CardId},`）。kernel >= 6.16 起 SSM4567/NAU8825/DMIC 只暴露 PCM device `0`；HDMI 卡（`avs_hdaudio`）仍保有 device `0`-`2`（HDMI1-HDMI3）。下方的 device `0` 索引與 `speaker-test` 範例僅為新編號範例；舊編號下請使用 `aplay -l` 列出的 SSM4567 裝置（通常為 `,1`）。
* **根本原因**：kernel >= 6.16 重新命名 AVS 卡（`AVS I2S SSM4567`、`AVS I2S NAU8825`、`AVS DMIC`、`AVS HDMI`）並重編 FE PCM 編號；發行版 UCM 仍引用 `hw:${CardId},1`（SSM4567/NAU8825）與 `,2`（DMIC），PipeWire 的 ACP 後端開不了 PCM、建不出 HiFi profile，所有卡停留在 profile `off`，沒有硬體 sink，PipeWire 只能退回靜音的 `Dummy Output`——應用程式「播放成功」卻無聲（exit 0）。完整鏈路見 [audio/docs/root-cause.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/root-cause.md)。
  * `alsaucm -c hw:SSM4567 dump text` 可能 exit 0 並顯示 `Verb.HiFi`，但 profile 仍建構失敗——解析成功**不代表** PCM 開得起來。
  * 次要：HDMI 與喇叭的優先權平手，由 `50-avs-chell.conf` 修正（喇叭 1500 > HDMI 500；主要在有帶音訊的螢幕時才影響）。
* **解決方法**：執行本專案一鍵安裝指令：

  ```bash
  sudo bash ./audio/install-audio.sh --install   # conf.d 符號連結 + ,1/,2 -> ,0 + mixer + WirePlumber
  bash ./audio/diagnose-audio.sh
  wpctl status                              # 應見 Built-in Speakers (SSM4567) + Internal Digital Mic (DMIC)
  speaker-test -D plughw:SSM4567,0 -c2 -l1   # 僅新編號
  ```

  > **`alsa-ucm-conf` 套件更新後請重跑安裝器**：更新會覆寫已修補的 UCM HiFi 檔，`,1`／`,2` 舊索引會回來，也可能將頂層 SSM4567 `Hewlett_Packard-Chell-1.0.conf` 的 BootSequence Master 還原為 `255`（+24 dB，第一步近滿刻度；見第 4.1 節）。請先執行 `bash ./audio/install-audio.sh --check`——新編號：重跑以重新修補（BootSequence 回到 `191`，`255` 會由 `--check`／`diagnose-audio.sh` 警告）；舊編號原廠（`,1`／`,2`）：重跑以重新修補 UCM 中的 BootSequence 增益（PCM 索引保持不動；`conf.d` symlink、WirePlumber 設定與 mixer 也會一併執行）；舊編號且 UCM 已為 `,0`：安裝器會於 PCM 步驟依設計中止，請依第 5 節還原原廠／停用 obsolete 代替盲目重跑。
  Chell 使用 Intel AVS（`snd_soc_avs`），不需要 SOF UCM（與 c640 的 `sof-rt5682` 不同）。

### 4.1 登入後喇叭音量極低或無聲

* **根本原因**：登入時 WirePlumber 會還原它儲存的節點音量（實測低至 `0.06`）並寫回 `DSP Volume`，覆蓋安裝器設定；重裝/重新開機後 `Left/Right Master` 也會重置到 `15/255 (-66 dB)`（硬體暫存器 `0.375 dB/step` 下為 `-66.00 dB`）、`DSP Volume` 回到 `0`，等效靜音但開關顯示 `[on]`。
* **檢查**：`wpctl get-volume @DEFAULT_AUDIO_SINK@`（diagnose 腳本在低於 `0.2` 時警告）。
* **解決方法**：持久旋鈕是 `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5`；若 mixer 本身被重置，請先執行 `bash ./audio/install-audio.sh --check`，再重跑 `sudo bash ./audio/install-audio.sh --install`（會先將 Left/Right Master 設為 `191` 並讀回確認 `<= 191`，確認安全後才調高 `DSP 1500000000`、開啟 Speaker/Boost 開關並執行 `alsactl store`；僅在 `amixer` 存在且 `info` 成功時防禦性靜音並略過 store，若缺 `amixer` 或 `info` 失敗且 `/proc/asound/cards` 列出 SSM4567 或不可讀，則略過 `alsactl store` 而不執行靜音）——舊編號且 UCM 已為 `,0` 時安裝器會依設計中止，請依第 5 節還原原廠／停用 obsolete 代替盲目重跑。
* **異常大聲（相反面）**：喇叭突然異常大聲，第一段音量即接近滿刻度。**根本原因**：頂層 `/usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` 的 SSM4567 `BootSequence` 會在**初始音效卡設定／`alsactl init`** 且沒有已儲存狀態或重新初始化時把 Left/Right Master 設為 `255`（+24 dB）（並寫入 `/var/lib/alsa/asound.state`；狀態存在後，`alsactl restore` 會還原已儲存值而非重跑 `BootSequence`，與 `FixedBootSequence`、verb `EnableSequence` 及即時 mixer 值不同；注意 `install_audio` 本身會在 `fix_mixers()` 前執行 `alsactl init`）；6% 第一步為 DSP 端 -24 dB，淨增益約 0 dB（滿刻度輸入時輸出 0 dBFS），更高步會削波。**檢查**：`amixer -cSSM4567 cget name='Left Master Playback Volume'`（與 Right）顯示 `: values=255`（有別於中繼資料的 `values=1`），且 `grep -E "(Left|Right) Master Playback Volume" /usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf`。**解決方法**：重跑 `sudo bash ./audio/install-audio.sh --install`，以 `python3 -I` 嚴格頂層解析與原子 staging + 含 `dev/ino/size/uid/gid/mode/SHA-256` 的 TOCTOU 檢查 + `mv -fT` 置換（不保留 xattr/ACL/hardlink；對 symlink、非一般檔案、不可讀、空檔、二進位、格式錯誤，以及 ALSA dotted/prefixed/nested 覆寫如 `BootSequence.1`／`!BootSequence`／`If.x.True.BootSequence`、任何後面未接 `[` 的 `FixedBootSequence`、巢狀 `{}`/`[]`、`BootSequence` 內的 `Include`/`If`、帶前綴的 `cset` 與頂層 `BootSequence` 內引號 `cset` 參數中的奇數反斜線續行皆 fail-closed 拒絕修改），將該 canonical 檔案的 `BootSequence` `255` 修補為 `191`（`0 dB`），並經 manifest 備份與 `bootsequence_pkg_id` 來源追蹤（僅針對缺乏 `bootsequence_pkg_id` 的舊版 pre-provenance manifest 紀錄執行 `dpkg md5sums`/`rpm -Vf`/`pacman -Qkk` 逐檔三態完整性驗證；`force=1` 時原子清除），以便解除安裝/rollback 還原原始發行版檔案。若步驟 1 中止（缺失／空檔／不可讀／symlink／非一般檔案／二進位／格式錯誤），請先執行 `--uninstall`，再檢查權限、檢視檔案或重新安裝 `alsa-ucm-conf` 後重試。`alsa-ucm-conf` 更新將 Master 還原為 `255` 後重跑 `--install` 會先刷新備份基線再修補；若較新套件直接提供原生 `191`（含透過 `bootsequence_pkg_id` 偵測到的 byte-identical 升級），重跑 `--install` 會刷新基線以便 `--uninstall` 保留新檔而非還原過期的 `255` 備份（手動／非套件提供的 byte-identical 檔案無法區分；若*未*先重跑 `--install` 就直接 `--uninstall`，仍會還原先前紀錄的基線）；若套件版本與檔案仍與安裝器修補後的原版完全一致，重跑為 no-op 並保留原始 `255` 備份。`bash ./audio/install-audio.sh --check` 與 `bash ./audio/diagnose-audio.sh` 會對陳舊 `255` 及異常檔案／即時狀態明確警告。gain 修補與 PCM 編號模式無關、均適用（舊編號原廠 `,1`／`,2`：PCM 索引保持原樣，Master 仍修補為 `191`）；唯一的舊編號例外是 UCM 已改寫為 `,0` 的舊編號情形，安裝器會先於 PCM 步驟中止、永遠到不了 gain 修補——請先修正 `,0` 索引（還原原廠舊編號 `,1`／`,2`，或依第 5 節改用新編號模式），再重跑。

### 4.2 內建麥克風 (DMIC) 無聲或裝置消失

* **根本原因**：與上方相同的 UCM PCM 索引問題——DMIC 擷取引用 `hw:${CardId},2`，但 kernel >= 6.16 只暴露 device `0`；安裝器也會把 `,2` 改寫為 `,0`。
* **檢查／解決方法**：

  ```bash
  bash ./audio/install-audio.sh --check          # 先行：偵測到的編號 + UCM 是否不符
  sudo bash ./audio/install-audio.sh --install   # 同時修 DMIC CapturePCM 索引（新編號）
  wpctl status                              # Sources: Internal Digital Mic (DMIC)
  arecord -l                                # 記下列出的 DMIC 擷取裝置
  aplay -l                                  # 記下列出的 SSM4567 播放裝置
  arecord -D plughw:DMIC,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav   # 僅新編號；舊編號 DMIC 通常為 ,2——請用列出的裝置
  aplay -D plughw:SSM4567,0 /tmp/mic.wav    # 僅新編號；舊編號 SSM4567 通常為 ,1——請用列出的裝置，或用其他裝置檢視 WAV
  ```

  若 `--check` 顯示舊編號且 UCM 已為 `,0`，安裝器會依設計中止——請依第 5 節還原原廠／停用 obsolete 代替盲目重跑。`dmesg` 的 DMIC NHLT 警告 `Endpoint format configuration not found` 無害。

### 5. 耳機麥克風無聲

* **解決方法**：`arecord -l` 檢查列出的 `NAU8825` 擷取裝置；用 `wpctl status` 查看 Sources（來源清單）。
* **驗證**：`wpctl status` 的來源應為 **Headset Mic**（不是 DMIC）且未靜音，並直接測試擷取：

  ```bash
  arecord -l   # 記下 NAU8825 擷取裝置
  arecord -D plughw:NAU8825,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav   # 僅新編號
  aplay -l   # 記下 NAU8825 播放裝置
  ```

  device `0` 範例僅適用於新編號；舊編號可能列出 device `1`——擷取與播放都請使用列出的裝置。若音效卡／profile 處於 off，請先執行 `bash ./audio/install-audio.sh --check`；僅在偵測到的編號下屬於可修復的不符時，才重跑 `sudo bash ./audio/install-audio.sh --install`（新編號：陳舊的 `,1`／`,2`；舊編號：保留原廠 `,1`／`,2`）。舊編號但 UCM 已為 `,0` 時，安裝器會依設計中止——**不要**盲目重裝；請還原原廠 UCM（重新安裝 `alsa-ucm-conf` 或使用安裝器備份——見 [audio/docs/upstream.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/upstream.md) 的 obsolete 編號程序），或停用 `obsolete_card_names` 並重新開機，再依第 4 節重跑。

### 5.1 耳機插入後喇叭仍出聲，或無法自動切換

* **解決方法**：先重新啟動當前使用者的 WirePlumber 服務（第一步嘗試）：

  ```bash
  systemctl --user restart wireplumber
  ```

* **驗證**：`wpctl status` 應顯示 Headphones 為預設 sink；並檢查插孔偵測（`amixer -c NAU8825`，看 Jack／Headphone 開關）。此硬體的自動切換**尚未完全驗證**，可能需要手動執行 `wpctl set-default <Headphones-id>`。

### 5.2 睡眠喚醒後音效靜音

* **解決方法**：

  ```bash
  systemctl --user restart pipewire wireplumber
  ```

* **驗證**：查看 `wpctl status`，或執行 `bash ./audio/diagnose-audio.sh`。若仍靜音，請重新檢查第 4.1 節的 mixer 值（`Left/Right Master`、`DSP Volume`）。

---

## ⌨️ 鍵盤與輸入問題 (Keyboard)

### 6. 頂排功能鍵（上一頁/重新整理/亮度/音量）按了無反應

* **根本原因**：系統缺少 `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` 掃描碼映射。
  預設 `systemd-hwdb` 映射提供 ChromeOS／多媒體動作鍵（Back、Forward、Refresh、Fullscreen/F11、Overview/Scale、亮度、靜音與音量），本身不產生 F1-F10。（#42 閘門：見下方「安裝被拒絕」）
* **解決方法**：

  ```bash
  bash ./setup.sh --keyboard
  ```

### 6.1 想要 F1-F10、用 Search+Backspace 產生 Delete，或將 Search 鍵設定為「短按 CapsLock、長按 Super/Meta」

* **解決方法**：先安裝並套用 hwdb 頂排映射（第 6 項；`bash ./setup.sh --keyboard`），因為 keyd 設定綁定 hwdb 鍵名。再依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) 的正式流程操作（中文版：[keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)）：唯讀檢查、決策關卡（全新安裝時，`chell.conf` 已存在表示停止——不要覆寫它；既有的唯一擁有者設定只能經由「更新既有安裝」小節更新；只有萬用字元的 `default.conf` 不衝突）、唯一快照、啟用前驗證、現行 invocation 驗證與完整還原。流程會將選用設定安裝為 `/etc/keyd/chell.conf`，不會取代 `/etc/keyd/default.conf`；遷移時會先備份該檔案，只編輯 `[ids]` 中 Chell 的擁有權（單一符合的 id 行，或以有序排除保留更廣泛的 id），其他 id 與綁定皆保持不變。
* **行為**：按住 Search 時會立即作為 Meta/Super（`overload(meta, capslock)` + `[global] overload_tap_timeout=200`：輕觸 → CapsLock、按住 → Meta 層）；短於 200 ms 且按住 Search 期間未按其他鍵的輕觸才送出 CapsLock（≥200 ms 或期間按過其他鍵則不會）。Search+頂排無論放開順序都會產生 F1-F10；單按頂排鍵則保留其多媒體/動作鍵。在同一 `[meta:M]` 層中，按住 Search/Meta + Backspace → `Delete`（此綁定在 `cros.conf` 中預設啟用）；單按 Backspace 仍為 Backspace。
* **選用的左側 Alt+Backspace → `Delete`（預設未啟用）**：絕不直接編輯 `/etc/keyd/` 下的生效中檔案，也絕不將 repo 的 `cros.conf` 複製覆寫至既有或已客製化的設定。請只依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md)（中文版：[keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)）的自包含「更新既有安裝」小節操作：它只暫存並驗證單一擁有者設定，只啟用該檔案；配對存在時取消兩行註解，配對缺失時依小節所述新增或合併 `[alt:A]` 區塊（本機 `backspace` 綁定衝突時停止）；它保留已記錄的服務狀態（已停止或 disabled 的服務不會僅因更新而被 enable 或啟動，即時驗證延至下次啟動時依當時的服務狀態判斷：active 則驗證、仍 inactive 則延後、`failed`／未知或原 active 現已停止則失敗並還原）、驗證新的現行 invocation 仍匹配同一擁有者，並在出錯時只還原該擁有者。不要以安裝或遷移的啟用／還原步驟替代它；還原經由同一小節進行。它可與 Search 綁定共存，右側 Alt／AltGr（`rightalt`／`altgr`）維持不變。取捨：左側 Alt+Backspace 在終端機中通常是刪除前一個字，因此啟用後會在內建鍵盤上全系統取代該行為。
* `k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分。USB/藍牙外接鍵盤有不同 id，會保有自己的設定；任何宣稱 `0001:0001` 的其他 AT 鍵盤（例如 PS/2、uinput）也會符合。
* **裝置探索／日誌證據**：若不清楚內建鍵盤的 device id，先停止 `keyd`（`sudo systemctl stop keyd`），執行 `sudo keyd.rvaiya monitor`（Debian/Ubuntu 套件）或 `sudo keyd monitor`（原始碼編譯），按下 Search 與任一頂排鍵，記下**完整**的 device id，再執行 `sudo systemctl start keyd`。若要查看目前服務 invocation 的日誌，請使用 `journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"`。
* `keyd check` 需 keyd >= 2.6。`keyd.rvaiya` 是 Debian/Ubuntu 的**套件**執行檔（服務仍名為 `keyd`）；原始碼編譯會安裝 `keyd` 於 `/usr/local/bin/keyd`，因此該處適用 `keyd check ...`。Ubuntu 26.04 內建 2.5.0，指令會印出用法並以 0 結束，但**不會驗證任何內容** — 正式流程的備援步驟已涵蓋此情況。
* X11 使用者在重啟 `keyd` 後可能需重新套用 `setxkbmap`。若設定錯誤導致無法打字，keyd 的緊急序列（同時按住 `Backspace` + `Escape` + `Enter`）**只是緊急停止**：不會還原檔案，且服務仍啟用時，下次啟動／開機仍會載入壞設定。請先保留 root shell 或第二個 TTY。

---

## 🔋 EC／電源

### 7. `/dev/cros_ec` 缺失

* **檢查**：`ls -l /dev/cros_ec`。預設權限下它可能是 `crw-------` 僅 root 可讀寫——此時請使用 `sudo ectool`。執行 `./ec/install-ec.sh` 之後應為 `crw-rw----+`、屬主 root、屬組 `plugdev`（模式 `0660`；結尾的 `+` 是 udev 規則賦予的 `uaccess` ACL，不屬於模式本身）。
* **解決方法**：確認使用 MrChromebox UEFI，而非原廠 ChromeOS 韌體。
* **若節點完全缺失**，先檢查再假設韌體問題：`lsmod | grep cros_ec`、`dmesg | grep cros_ec`，以及 `/sys/class/chromeos/cros_ec` 綁定。

### 8. 電池充過所選上限（預設 90%），或出現 `ERROR: Old EC doesn't support sustainer`

* **症狀**：下達 `ectool chargecontrol normal 80 90` 出現 `ERROR: Old EC doesn't support sustainer`，
  或是系統在重新開機、睡眠喚醒後充超過您所選的上限（預設 90%；想要 85% 請傳入 `85`）。
* **根本原因**：
  1. HP Chromebook 13 G1 (Chell) 搭載 ChromeOS EC v1 韌體 (`chell_v1.9.425`)。EC v1 僅支援硬體狀態切換
     (`normal`, `idle`, `discharge`)，韌體內部不支援自動維持百分比區間的 Sustainer 演算法。
  2. 執行機制是使用者空間輪詢：守護程式在清醒時每 30 秒輪詢一次，睡眠鉤子在喚醒時重新評估一次。因此暫態空窗仍然存在：(a) 開機時、守護程式啟動前；(b) **睡眠期間本身**——在 AC（接電源）且電量低於上限時進入睡眠：最後一次清醒評估選的是 `auto`／`normal`，睡眠期間使用者空間凍結，EC 可持續以 `normal` 充電並超過上限，直到喚醒鉤子抑制充電為止（例如以 80% 對 85% 上限進入睡眠）；(c) 喚醒時、post 鉤子重新評估之前。若進入睡眠時已達／超過上限，最後一次清醒評估選的是 `inhibit-charge`／`idle`；喚醒鉤子依該次評估重新主張此帶入的狀態（是依該次評估的重新主張，並非 sysfs 的絕對保證）。
* **解決方案**（有效範圍 20–95，預設 90）：
  1. 使用專案強化後的 `c640-battery-limit.service` 與 `c640-ec-sleep.sh`：

  ```bash
  ./ec/install-ec.sh --enable-battery-limit   # 預設 90%；想要 85% 請改為 --enable-battery-limit 85
  ```

  2. 該服務（`WantedBy=multi-user.target`）隨開機啟用，於 `multi-user.target` 啟動——開機時守護程式啟動前有短暫空窗；以守護程式 (`c640-ec-control battery-daemon`，上限於啟動時讀自 `/etc/default/c640-battery-limit`) 運作。`c640-ec-sleep.sh` 經由 system-sleep post 鉤子在喚醒時重新評估一次，並僅在服務處於運作中、設定檔語法受支援且有效、且 daemon 已發布的快照仍與設定一致時，才即時讀取 `/etc/default/c640-battery-limit` 的最新百分比。若服務未運作或狀態無法確認，鉤子會略過重新評估，因此手動設定的 `battery-full`／`battery-idle` 會跨喚醒持續。若服務處於運作中但設定檔語法不受支援或無效、或快照與設定不一致，則略過評估，由執行中的 daemon 保持權威。執行評估時，這能結束喚醒後的超充，但無法復原睡眠期間已跨過上限的充電。它會嘗試在不依賴 EC Sustainer 的情況下下達 AC 旁路 (`idle` / `inhibit-charge`)（盡力而為，見下方驗證說明）。
  3. **之後更改門檻**：重跑 `--enable-battery-limit <pct>` 會更新 `/etc/default/c640-battery-limit`；若服務已在執行，安裝程式本身會重啟該服務，並在宣稱新值生效前驗證新的 invocation 與已發布的上限——此路徑不需額外重啟。手動重啟僅作為後備：手動編輯（例如以 `sudoedit` 修改 `/etc/default/c640-battery-limit`）後、或安裝程式回報失敗時才需要；單獨執行 `systemctl enable --now` **不會**重啟執行中的守護程式，守護程式會繼續使用啟動時讀到的舊百分比（迴圈為 30 秒），可能在 30 秒內重新啟用充電，而喚醒鉤子僅在服務運作中且快照與新檔案一致時才重新評估——兩者因此不一致。下列手動重啟在此情況下**必須**執行：

  ```bash
  sudo systemctl restart c640-battery-limit.service
  journalctl -u c640-battery-limit   # 驗證啟動時的上限
  cat /sys/class/power_supply/BAT0/charge_behaviour
  ```

     `c640-ec-control status` 不會印出充電電流，不要在那裡找。接上 AC 且電量達上限時，`charge_behaviour` 應顯示 `[inhibit-charge]`（使用電池時它會重置為 `auto`／`normal`）。執行為盡力而為，且兩個通道各自獨立、失敗時靜默略過：`charge_behaviour` 檔案不存在、sysfs 寫入失敗，或 `ectool` 缺失／失敗時都會被靜默略過——一個通道不可用時，另一通道可能仍有效。若檔案不存在，或在 AC 且達上限時未顯示 `[inhibit-charge]`，請勿假定上限已執行。另注意 `battery-limit`／`battery-eval` 只是一次性評估目前的 AC／電量狀態，不會持續監控，且執行中的守護程式會在下一輪覆寫其結果。

#### 變更充電上限失敗

若啟用或驗證失敗，安裝器會嘗試還原本次操作前的設定與服務狀態。
若其他程序也修改了 `/etc/default/c640-battery-limit`，安裝器可能無法安全還原。
如果錯誤訊息列出救援副本，請先與現有設定檔比對，再決定要保留哪些修改。
`BATTERY_LIMIT` 的有效範圍是 20–95。

請分別執行 `systemctl is-enabled c640-battery-limit.service` 和
`systemctl is-active c640-battery-limit.service`。只有前者回傳 `enabled`
才表示已設定為持續開機啟動。若服務原本正在執行，還原所需設定後請重新啟動服務以載入上限。
喚醒鉤子若無法取得服務鎖，會跳過這次評估。執行中的守護程式會在下一次輪詢時重新檢查。

### 9. 闔上上蓋睡眠一整夜耗電過多 (超過 5~8%)

* **背景**：Chell 暴露 `[s2idle] deep`（s2idle 為預設、deep 可用），但**沒有硬體 S0ix** Modern Standby——詳見 [power-and-suspend.md](deep-dive/power-and-suspend.md)。不要假設根因保證是 Package C10 (SLP_S0#)，也不要假設 ASPM 就是故障：先量測，再逐項更改。

  1. **先診斷**——記錄基線耗電（以相當時長的闔上上蓋期間前後的電池 % 為準），再檢查：

     ```bash
     bash ./scripts/check-s0ix.sh
     bash ./power/install-power.sh --check
     cat /sys/power/mem_sleep
     cat /sys/module/pcie_aspm/parameters/policy
     iw phy                     # 若 phy0 不對，先由此找 phy 名稱
     iw phy phy0 wowlan show
     ```

     `iw` 可能需要先由您的發行版套件安裝。注意隨附的 TLP 設定已設 `PCIE_ASPM_ON_BAT=powersupersave`（`power/tlp/99-hp-chell.conf`），所以電池模式下 ASPM 通常已在最積極的設定。

  2. **停用 Wi-Fi 睡眠喚醒**（Intel 7265 WoWLAN）：

     ```bash
     sudo iw phy phy0 wowlan disable
     ```

     此為**僅執行期間有效**：重新開機與介面重置後會恢復，請在重新開機後重新套用，或透過網路管理程式持久設定。此項單獨變更後請重新量測耗電。

  3. **確認省電守護程式已啟用**：`bash ./setup.sh --power` 在 Debian/Fedora/Arch/openSUSE 家族會嘗試安裝 `thermald`＋`tlp`。安裝器會先擷取兩者的服務狀態（兩者都會嘗試），任一服務狀態擷取失敗時會在啟用任何服務前中止（沒有已持久化基線就不啟用），再以 `systemctl enable --now thermald` 與 `systemctl enable --now tlp` 啟用（兩者都會嘗試）；若任一擷取失敗或任一啟用失敗（兩者啟用都會嘗試並記錄失敗；失敗的 `systemctl enable` 並非交易式操作，因此啟用狀態可能已部分變更），會回傳 1 且不印出成功區段，透過 setup 的 `set -e` 使電源安裝以及 `--all` 執行失敗。重跑會沿用已儲存的基線（首次記錄優先）。在 NixOS／不支援的發行版上不會安裝套件（請以宣告式或手動方式安裝），但設定檔仍會部署。請以 `systemctl is-active thermald tlp` 驗證——`bash ./power/install-power.sh --check` 只會警告 `thermald` 未啟動，不會回報 `tlp` 或 `power-profiles-daemon` 未啟動。請使用 `power-profiles-daemon` **或** TLP，不要同時使用兩者。

  4. **僅最後手段實驗——`pcie_aspm=force`**：強制啟用 ASPM 可能造成系統鎖死（kernel 文件），所以不要無條件持久寫入，也不要假設它一定能修復耗電或進入 C10。僅進行暫時性的一次開機編輯（GRUB 系統上使用 GRUB `e` 選單，在本次開機的 `linux` 行尾端加上 `pcie_aspm=force`）；若鎖死，在同處移除並正常開機。只有在一次開機／一個睡眠週期的測試確實有幫助時，才依下方標準程序持久寫入（Fedora：請使用（b）ASPM 實驗區塊，它會固定並記錄確切 kernel 路徑供標準程序還原使用；絕不使用 `DEFAULT` 或 `ALL`；Debian/Ubuntu/openSUSE/Arch：將它加入 `/etc/default/grub` 的 `GRUB_CMDLINE_LINUX_DEFAULT`，再依說明重新產生並重建；NixOS：加入 `boot.kernelParams`；systemd-boot：請使用 systemd-boot 章節中的 ASPM 實驗區塊，它會儲存 `aspm-` 備份），並驗證實際啟動條目，僅在設定產生與 initramfs 重建都成功時才重新開機，並重新量測。移除：以相同方式只撤銷該參數（Fedora：以同一個已記錄的 kernel 路徑搭配 `--remove-args="pcie_aspm=force"`；絕不使用 `DEFAULT`），重新產生並重建，僅在兩者都成功時才重新開機，並重新量測。每種情況都請量測變更前後差異。

**發行版開機設定說明（標準）：本第 9 節說明為標準程序；快速上手指南第 1 步、上方第 2 節與下方第 11 節的簡短形式，以及 [UNINSTALL.md](UNINSTALL.md)，皆連結至此處。**

* **順序規則——先寫入所有檔案，再做一次最終重建：** 先安裝或還原**所有**檔案（modprobe conf **與**核心參數），再執行**一次**最終成功的 bootloader 重新產生**與** initramfs 重建、驗證實際啟動條目，並**僅在兩者都成功時**才重新開機（腳本的 `|| true` 嘗試不算成功）。重新開機後請驗證：`cat /proc/cmdline`（無 `nomodeset`；僅在您已持久寫入該第 9 節實驗時才會有 `pcie_aspm=force`）、`lsmod | grep i915`，以及 `cat /sys/module/i915/parameters/enable_psr /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc`（隨附 modprobe conf 生效時，預期為 `0 0 0`）。
* **腳本範圍：** `fix-graphics.sh` 在 `nomodeset` 分支中先寫入共用 modprobe conf（modprobe 部署或依賴登記失敗會在編輯 GRUB 前中止），再嘗試 Debian/Arch GRUB 重新產生與 Debian initramfs 更新（兩者皆以 `|| true` 容忍失敗）；`power/install-power.sh` 寫入相同 modprobe conf，但完全不做重建——因此即使腳本執行「成功」，在所有檔案就位後仍須手動執行最終重建（見下方）。

**Debian/Ubuntu：**

```bash
backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)" &&
  [ ! -e "$backup" ] &&
  sudo cp -a /etc/default/grub "$backup" &&
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub &&
  sudo update-grub &&
  sudo update-initramfs -u
```

第 9 節實驗則在**同樣備份後**，改為將 `pcie_aspm=force` 加入 `/etc/default/grub` 的 `GRUB_CMDLINE_LINUX_DEFAULT`（撤銷時僅移除該參數），再依上文重新產生並重建。

**openSUSE（傳統 GRUB，無 BLS）：**

```bash
backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)" &&
  [ ! -e "$backup" ] &&
  sudo cp -a /etc/default/grub "$backup" &&
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub &&
  sudo grub2-mkconfig -o /boot/grub2/grub.cfg &&
  sudo dracut --regenerate-all --force
```

`pcie_aspm=force` 的加入／移除經由 `GRUB_CMDLINE_LINUX_DEFAULT`，方式同上 Debian/Ubuntu（同樣備份後）。

**Arch：**

```bash
backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)" &&
  [ ! -e "$backup" ] &&
  sudo cp -a /etc/default/grub "$backup" &&
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub &&
  sudo grub-mkconfig -o /boot/grub/grub.cfg &&
  sudo mkinitcpio -P
```

若您在 Arch 上使用 dracut 而非 mkinitcpio，請以 `sudo dracut --regenerate-all --force` 取代上方的 `mkinitcpio` 行。`pcie_aspm=force` 的加入／移除經由 `GRUB_CMDLINE_LINUX_DEFAULT`（同樣備份後）。

**Fedora（傳統 BLS）：核心參數為每個 BLS 條目經 `grubby` 設定**

單獨使用 `grub2-mkconfig` 在此**不可靠**：若未通過支援的 `--update-bls-cmdline` 處理，它可能不改變 BLS 條目，而依 `GRUB_CMDLINE_LINUX` 重寫也可能捨棄僅經 grubby 加入的參數——因此請最後執行 `grubby` 並驗證。請先儲存目前參數（BLS／`grubby` 編輯包含手動編輯，皆**不在**安裝清單中）。此基線非空時永不覆寫；請以 `sudo less /var/backups/chell/grubby-before.txt` 讀取。供後續 kernel 使用的各 kernel 變更前記錄位於 `/var/backups/chell/grubby-before.d/`（同樣只寫入一次）。任何之後／目前的快照請寫入不同檔案，例如 `/var/backups/chell/grubby-current.txt`。

**（a）一般顯示修復**（移除 `nomodeset`、驗證、重建；若基線或已驗證的各 kernel 記錄無法儲存則跳過修復）：

```bash
if sudo install -d -m 700 /var/backups/chell &&
   sudo sh -c '[ -s /var/backups/chell/grubby-before.txt ] ||
     { grubby --info=ALL > /var/backups/chell/grubby-before.txt.tmp &&
       [ -s /var/backups/chell/grubby-before.txt.tmp ] &&
       mv /var/backups/chell/grubby-before.txt.tmp /var/backups/chell/grubby-before.txt; }'; then
  kernel="$(sudo grubby --default-kernel)"
  info="$(sudo grubby --info="$kernel" 2>/dev/null)"
  cur_args="$(printf '%s\n' "$info" | sed -n 's/^args=//p')"
  record="/var/backups/chell/grubby-before.d/$(basename "$kernel").txt"
  in_baseline="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { print "yes"; exit } }
  ' /var/backups/chell/grubby-before.txt)"
  baseline_args="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { for (j = 1; j <= n; j++) if (lines[j] ~ /^args=/) { print substr(lines[j], 6); exit } } }
  ' /var/backups/chell/grubby-before.txt)"
  if [ -z "$kernel" ] || ! sudo test -e "$kernel" || [ -z "$info" ]; then
    echo "STOP: cannot resolve the default kernel entry - nothing changed." >&2
    false
  elif ! printf '%s\n' "$info" | grep -qE '^args='; then
    echo "STOP: cannot read the args line for $kernel - nothing changed." >&2
    false
  elif ! printf '%s\n' "$cur_args" | grep -qw nomodeset; then
    if sudo test -e "$record" ||
       printf '%s\n' "$baseline_args" | grep -qw nomodeset; then
      echo "nomodeset is already removed from $kernel - the initramfs rebuild may still be pending; rerunning it."
      sudo dracut --regenerate-all --force
    else
      echo "nomodeset is not set on $kernel - nothing to do."
    fi
  elif [ -n "$in_baseline" ] && [ "$baseline_args" != "$cur_args" ]; then
    echo "STOP: saved baseline args for $kernel differ from the current entry - reconcile by hand before retrying." >&2
    false
  elif [ -n "$in_baseline" ] ||
    { sudo install -d -m 700 /var/backups/chell/grubby-before.d &&
      { sudo test -e "$record" ||
        { printf '%s\n' "$info" | sudo tee "$record.tmp" >/dev/null &&
          sudo test -s "$record.tmp" &&
          sudo mv -n "$record.tmp" "$record"; }; } &&
      sudo test -s "$record" &&
      sudo grep -qxF "kernel=\"$kernel\"" "$record" &&
      [ "$(sudo sed -n 's/^args=//p' "$record")" = "$cur_args" ]; }; then
    sudo grubby --update-kernel="$kernel" --remove-args="nomodeset" &&
      info="$(sudo grubby --info="$kernel")" &&
      printf '%s\n' "$info" | grep -E '^kernel=' &&
      args_line="$(printf '%s\n' "$info" | grep -E '^args=')" &&
      printf '%s\n' "$args_line" &&
      ! printf '%s\n' "$args_line" | grep -qw nomodeset &&
      sudo dracut --regenerate-all --force
  else
    echo "STOP: no verified pre-edit record for $kernel - kernel arguments unchanged." >&2
    echo "If $record exists, inspect it and /var/backups/chell/grubby-before.txt; reconcile by hand before retrying." >&2
    false
  fi
else
  echo "Baseline was not saved - aborting without changing kernel arguments." >&2
  false
fi
```

`--update-kernel="$kernel"` 僅改變一個明確的 BLS 條目：它不會改寫共用的預設值（`/etc/kernel/cmdline`、`GRUB_CMDLINE_LINUX`），且當 kernel 更新建立新條目時該變更即遺失——請在 kernel 更新後重新套用。除非您自己有那些共用預設值的變更前記錄，否則此處絕不使用 `ALL`。請依已儲存基線或各 kernel 記錄、逐參數僅還原**您自己的**變更：僅在已儲存記錄中原有 `nomodeset` 且您已移除它時，才經由該確切 kernel 路徑重新加入：

```bash
sudo less /var/backups/chell/grubby-before.txt   # 與目前條目比對
sudo grubby --info=ALL | grep -E '^(kernel|args)='
# 以下為原本有 nomodeset 的單一條目範例（必須使用其確切 kernel= 路徑）：
kernel='/boot/vmlinuz-<version>'   # 請將 <version> 換成確切的 kernel 版本
baseline="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
  { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { print; exit } }
' /var/backups/chell/grubby-before.txt)"
if [ -z "$baseline" ]; then
  baseline="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { print; exit } }
  ' "/var/backups/chell/grubby-before.d/$(basename "$kernel").txt" 2>/dev/null)"
fi
if [ -z "$baseline" ]; then
  echo "STOP: $kernel is not in the saved baseline or a per-kernel record - not re-adding nomodeset." >&2
  false
elif ! printf '%s\n' "$baseline" | grep -E '^args=' | grep -qw nomodeset; then
  echo "STOP: nomodeset was not in the saved record for $kernel - not re-adding it." >&2
  false
else
  sudo grubby --update-kernel="$kernel" --args="nomodeset" &&
    sudo grubby --info="$kernel" | grep -E '^(kernel|args)=' &&
    sudo grubby --info="$kernel" | grep -E '^args=' | grep -qw nomodeset
fi
```

在 Silverblue/CoreOS（rpm-ostree）上，修復方式為 `sudo rpm-ostree kargs --delete=nomodeset`；僅在 kargs 變更成功時才重新開機，並以 `rpm-ostree kargs` 與 `cat /proc/cmdline` 確認。

**（b）選用的 ASPM 實驗**——僅在成功完成一次開機測試後，並通過此決策關卡：

僅在上述第 4 項的一次開機測試**確實有幫助**、且您接受強制 ASPM 可能導致系統鎖死時才進行；否則請在此停止。請保留至少一個未動過的已知良好條目作為後備，只鎖定您測試過的條目，且此實驗絕不使用 `DEFAULT` 或 `ALL`。下方區塊會固定一次確切 kernel 路徑（取自執行中的 kernel；若不同請改貼您測試的路徑）、將其記錄於 `/var/backups/chell/aspm-kernel.txt`，並在變更前後驗證該條目：

```bash
record=/var/backups/chell/aspm-kernel.txt
sudo install -d -m 700 /var/backups/chell
kernel="/boot/vmlinuz-$(uname -r)"   # 或改貼您測試過的確切 kernel 路徑
info="$(sudo grubby --info="$kernel" 2>/dev/null)"
if ! sudo test -e "$kernel" || [ -z "$info" ]; then
  echo "STOP: cannot resolve the exact kernel entry." >&2
  false
elif sudo test -e "$record"; then
  echo "STOP: $record exists - finish the previous ASPM rollback first:" >&2
  sudo cat "$record" >&2
  false
elif printf '%s\n' "$info" | grep -E '^args=' | grep -qw pcie_aspm=force; then
  echo "pcie_aspm=force is already on $kernel - not adding it twice." >&2
  false
else
  printf '%s\n' "$kernel" | sudo tee "$record" >/dev/null &&
    printf '%s\n' "$info" | grep -E '^(kernel|args)=' &&
    sudo grubby --update-kernel="$kernel" --args="pcie_aspm=force" &&
    sudo grubby --info="$kernel" | grep -E '^(kernel|args)=' &&
    sudo grubby --info="$kernel" | grep -E '^args=' | grep -qw pcie_aspm=force &&
    sudo dracut --regenerate-all --force
fi
```

此實驗會將確切 kernel 路徑記錄於 `/var/backups/chell/aspm-kernel.txt`，因此還原不會在下次 kernel 更新時漂移到新的預設條目。僅在 grubby 更新與 initramfs 重建都成功時才重新開機，驗證實際啟動條目並重新量測。在 Silverblue/CoreOS 上請使用 `sudo rpm-ostree kargs --append=pcie_aspm=force`。

**ASPM 實驗的還原**（僅限同一已記錄條目）：

```bash
record=/var/backups/chell/aspm-kernel.txt
kernel="$(sudo cat "$record" 2>/dev/null)"
if [ -z "$kernel" ] || ! sudo test -e "$kernel"; then
  echo "STOP: no recorded kernel (or it no longer exists) - reconcile by hand; never re-resolve DEFAULT." >&2
  false
else
  sudo grubby --update-kernel="$kernel" --remove-args="pcie_aspm=force" &&
    info="$(sudo grubby --info="$kernel")" &&
    printf '%s\n' "$info" | grep -E '^kernel=' &&
    args_line="$(printf '%s\n' "$info" | grep -E '^args=')" &&
    printf '%s\n' "$args_line" &&
    ! printf '%s\n' "$args_line" | grep -qw pcie_aspm=force &&
    sudo dracut --regenerate-all --force &&
    sudo rm -f "$record" ||
    { echo "STOP: removal was not verified or rebuild failed - $record kept; inspect the entry." >&2; false; }
fi
```

若已記錄的 kernel 已不存在，請停止，手動核對並修正；絕不重新解析 `DEFAULT`。在 Silverblue/CoreOS 上請使用 `sudo rpm-ostree kargs --delete=pcie_aspm=force`。僅在還原與重建都成功時才重新開機，並重新量測。

**NixOS：**

請在 `configuration.nix` 以宣告方式設定核心參數與 modprobe 選項——`boot.kernelParams`（例如第 9 節實驗的 `pcie_aspm=force`；`nomodeset` 只需不列出）與 `boot.extraModprobeConfig`，內容為隨附的兩行 `options i915 enable_psr=0 enable_fbc=0 enable_dc=0` 與 `options iwlwifi power_save=1 uapsd_disable=0`——再執行 `sudo nixos-rebuild switch`。不要經由手動編輯的 `/etc/default/grub` 或 `/etc/modprobe.d` 持久設定；移除方式是刪除 `configuration.nix` 中的參數／行，再次執行 `sudo nixos-rebuild switch`。

**systemd-boot：**

`sudo bootctl list` 會顯示條目路徑與類型。Type #1 條目是 `$entries/*.conf` 下可編輯的文字檔（其 `options` 行可直接編輯）；Type #2 條目是 UKI／產生的 `.efi` 映像，命令列已內建於映像中——絕不要編輯它們，請改動 `/etc/kernel/cmdline`（或您的 ukify／kernel-install 設定），並以 `kernel-install`／發行版工具重新產生、以 `bootctl` 驗證。

請先備份所選條目，僅在複製成功時才編輯。`entries` 依下列順序解析開機分割區：開機路徑（`bootctl --print-boot-path`；存在 XBOOTLDR 時為其路徑，否則為 ESP）、再來是 ESP（`bootctl --print-esp-path`）、最後才是 `/boot` 後備值。請將 `ENTRY_ID` 換成 `bootctl list` 顯示的完整條目檔名（例如 `arch.conf`），包含副檔名：

```bash
sudo install -d -m 700 /var/backups/chell/systemd-boot
sudo bootctl list
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
entry="$entries/ENTRY_ID"   # 僅限 Type #1 條目
sudo cp -a -n "$entry" /var/backups/chell/systemd-boot/ &&
  sudo cmp -s "$entry" "/var/backups/chell/systemd-boot/$(basename "$entry")" &&
  sudo sed -i '/^options /s/ *nomodeset//g' "$entry" &&
  sudo grep -H '^options' "$entry"
```

僅在已儲存的副本證明**每個**條目都帶有該參數時，才可將相同編輯套用至所有 Type #1 條目；請先全部複製，讓備份失敗時在任何編輯之前中止：

```bash
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
if sudo cp -a -n "$entries"/*.conf /var/backups/chell/systemd-boot/; then
  stale=
  for f in "$entries"/*.conf; do
    sudo cmp -s "$f" "/var/backups/chell/systemd-boot/$(basename "$f")" || stale="$stale $f"
  done
  if [ -n "$stale" ]; then
    echo "STOP: stale backup - restore/archive it first:$stale" >&2
    false
  else
    sudo sed -i '/^options /s/ *nomodeset//g' "$entries"/*.conf &&
      sudo grep -H '^options' "$entries"/*.conf
  fi
else
  echo "STOP: backup failed - entries left unchanged." >&2
  false
fi
```

若編輯失敗（例如條目不可變更），請先停止，並僅還原已改動條目的 `options` 行（作法同下方還原區塊：先 diff），再繼續。

備份只寫入一次，因此絕不要整個條目複製回去：kernel 更新後備份可能已過期，會連 `kernel=`／`initrd=` 一起還原，而不只是 `options`。若在新的 shell 中請重新定義 `entries` 與 `entry`，並將唯讀備份與目前條目 diff：下方區塊僅撤銷此程序所變更的參數，若 options 還有其他差異則會停止，要求手動核對並修正（較晚加入的 `resume=` 等參數會被保留）。然後驗證：

```bash
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
entry="$entries/ENTRY_ID"   # 與上方相同的條目
backup_name="$(basename "$entry")"   # 第 9 節 ASPM：backup_name="aspm-$(basename "$entry")"
token="nomodeset"                   # 第 9 節 ASPM：token="pcie_aspm=force"
op=remove                           # 第 9 節 ASPM：op=add
backup="/var/backups/chell/systemd-boot/$backup_name"   # 唯讀：絕不編輯
if ! sudo test -r "$backup" || ! sudo test -r "$entry"; then
  echo "STOP: cannot read $backup or $entry - nothing restored (after a completed ASPM rollback the backup is archived as $backup.done.*)." >&2
  false
elif ! back_rest="$(sudo sed '/^options /d' "$backup")"; then
  echo "STOP: cannot read $backup - nothing restored." >&2
  false
elif ! cur_rest="$(sudo sed '/^options /d' "$entry")"; then
  echo "STOP: cannot read $entry - nothing restored." >&2
  false
elif [ "$back_rest" != "$cur_rest" ]; then
  echo "STOP: backup and entry differ in more than the options line - fix this entry by hand:" >&2
  sudo diff -u "$backup" "$entry" >&2
  false
else
  old_count="$(sudo grep -c '^options ' "$backup" || true)"
  cur_count="$(sudo grep -c '^options ' "$entry" || true)"
  if [ "${old_count:-0}" -eq 1 ] && [ "${cur_count:-0}" -eq 1 ]; then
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
      sudo sed -i '/^options /s/$/ '"$token"'/' "$entry" &&   # 修復時移除的：放回去
        sudo grep -H '^options' "$entry"
    elif [ "$d" = "+$token" ] && [ "$op" = add ]; then
      sudo sed -i -E '/^options /{s/(^| )'"$token"'( |$)/\1/; s/ +$//}' "$entry" &&   # 實驗時加入的：移除
        sudo grep -H '^options' "$entry" &&
        sudo mv "$backup" "$backup.done.$(date +%Y%m%d%H%M%S)"
    elif [ -z "$d" ]; then
      if [ "$op" = add ] && sudo grep -E '^options ' "$entry" | grep -qw "$token"; then
        echo "STOP: $token is still in $entry but matches the backup - stale aspm- backup? reconcile by hand." >&2
        false
      elif [ "$op" = add ]; then
        echo "Nothing to undo for $token - archiving the blocking backup $backup."
        sudo mv "$backup" "$backup.done.$(date +%Y%m%d%H%M%S)" &&
          sudo grep -H '^options' "$entry"
      else
        echo "Nothing to undo for $token."
        sudo grep -H '^options' "$entry"
      fi
    else
      echo "STOP: entry changed since the backup - reconcile by hand:" >&2
      printf '%s\n' "$d" >&2
      false
    fi
  else
    echo "STOP: $backup or $entry does not have exactly one options line - reconcile by hand." >&2
    false
  fi
fi
```

若 diff 顯示 `options` 行以外的差異，請停止並手動修正該條目：此備份對它已過期。

此逐條目還原並不涵蓋共用的預設命令列：若您自己執行過 `--update-kernel=ALL`，它可能也已改動 `/etc/kernel/cmdline`（Fedora/BLS）或 `/etc/default/grub` 中的 `GRUB_CMDLINE_LINUX`（Debian/GRUB）。請以您自己的變更前記錄比對，若已變更則還原（修復程序會留下只寫入一次的 `/etc/default/grub.bak.*` 備份），之後重新產生開機載入程式與 initramfs。

僅第 9 節實驗（在一次開機測試有幫助後）可進行：請先儲存一份獨立的實驗前副本，再以上方的 `aspm-` 值重複使用該還原區塊（`backup_name="aspm-$(basename "$entry")"`、`token="pcie_aspm=force"`、`op=add`）；絕不重複使用 `nomodeset` 的備份：

```bash
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
entry="$entries/ENTRY_ID"   # 您測試過的 Type #1 條目
backup="/var/backups/chell/systemd-boot/aspm-$(basename "$entry")"
opts="$(sudo grep -c '^options ' "$entry" 2>/dev/null || true)"
if sudo test -e "$backup" || sudo test -L "$backup"; then
  echo "STOP: $backup already exists - finish the previous ASPM rollback first." >&2
  false
elif ! sudo test -r "$entry"; then
  echo "STOP: cannot read $entry - entry left unchanged." >&2
  false
elif sudo grep -E '^options ' "$entry" | grep -qw pcie_aspm=force; then
  echo "STOP: pcie_aspm=force is already in $entry - not adding it twice." >&2
  false
elif [ "${opts:-0}" -ne 1 ]; then
  echo "STOP: $entry does not have exactly one options line - reconcile by hand." >&2
  false
elif ! sudo cp -a -n "$entry" "$backup" || ! sudo test -r "$backup"; then
  echo "STOP: backup failed - entry left unchanged." >&2
  false
else
  sudo sed -i '/^options /s/$/ pcie_aspm=force/' "$entry" &&
    sudo grep -H '^options' "$entry" &&
    sudo grep -E '^options ' "$entry" | grep -qw pcie_aspm=force
fi
```

若 `bootctl` 無法回報開機路徑且 ESP 位於 `/efi` 或 `/boot/efi`，請改用該前綴取代 `/boot` 後備值。再執行您的發行版 initramfs 產生器（例如 `sudo update-initramfs -u`、`sudo dracut --regenerate-all --force` 或 `sudo mkinitcpio -P`）。

### 10. 闔上上蓋時筆電不會進入睡眠

* **解決方法**：確認 `/etc/systemd/logind.conf.d/99-hp-chell-lid.conf`
  （由 `bash ./power/install-power.sh` 安裝）或 `/etc/systemd/logind.conf` 中設定：

  ```ini
  [Login]
  HandleLidSwitch=suspend
  HandleLidSwitchExternalPower=suspend
  HandleLidSwitchDocked=ignore
  LidSwitchIgnoreInhibited=yes
  ```

  隨附的 drop-in 也另外設定了 `HandleLidSwitchDocked=ignore` 與 `LidSwitchIgnoreInhibited=yes`（即上方最後兩行）。在 NixOS 上，請在 `configuration.nix` 設定 `services.logind` 的 `lidSwitch` 並僅在重建成功後手動重新開機，不要編輯產生的 `/etc` 檔案。

  > **修改 logind 設定後請「重新開機」，不要執行 `systemctl restart systemd-logind`**：
  > 在桌面 session 進行中重啟 `systemd-logind` 會**登出所有已登入使用者**
  > （session leader 在 deserialization 時遺失，導致整個 GNOME session 崩潰，
  > 甚至看起來像系統當機）。新設定只在下次開機時生效，所以請重新開機（請先存檔）。登出桌面再登入並**不足夠**：它不會重啟系統的 `systemd-logind`。

  ```bash
  # 不要這樣做：
  # sudo systemctl restart systemd-logind

  # 請這樣做——重新開機後闔上上蓋規則即生效：
  sudo systemctl reboot
  ```

  *（2026-08-18 實測：重啟 systemd-logind 在 HP Chromebook 13 G1 上引發完整登出風暴，
  外觀上如同系統當機。）*

### 11. 打開上蓋喚醒後螢幕全黑（需按鍵/點擊才亮）

* **症狀**：闔上上蓋進入睡眠（睡眠模式 `[s2idle] deep`；s2idle 為預設、deep 可用）後打開上蓋，系統已喚醒（`PM: suspend exit`）
  但面板**全黑**，直到按鍵或點擊才亮。不是當機——輸入可正常抵達鎖定畫面。
* **根因（2026-08-18 兩個候選機制）**：
  1. **GNOME 使用者層再次黑畫面**（最可能，符合「按鍵即恢復」特徵）：
     `gsd-power` 在睡眠時關閉面板；螢幕護盾的鎖定動畫在顯示器關閉期間停滯，
     resume 後動畫完成、電源外掛又把螢幕**關回去**（GNOME/mutter#4111，
     修補候選 gnome-shell!3742——尚未合併）。
  2. **Skylake 的 i915 PSR resume bug**（drm/i915），
     或 kernel 7.0 的 eDP 背光回歸（drm/i915/kernel#16791、#16825）。
     可能性較低——那些 bug 不會因按鍵而恢復。
* **本專案的緩解措施**：`power/install-power.sh` 的 modprobe 調校
    `options i915 enable_psr=0 enable_fbc=0 enable_dc=0` 是 repo 針對
    睡眠/喚醒黑畫面的候選對策。2026-08-19 已安裝並重新開機，但**未解決本機的
    黑畫面問題**（仍須按鍵才亮——此為已知限制，並非已驗證的行為）。

    **主要方式——單一變數的 PSR-only 試驗：**僅以試驗檔案中**只有** `options i915 enable_psr=0` 來單獨測試 PSR 候選對策。整份隨附設定還另外設定 FBC/DC 與 iwlwifi，因此整份複製後無論有無變化，都無法歸因於 PSR 本身。

    先檢查基線——在加入試驗檔案前，先記錄目前已生效的設定：

    ```bash
    sudo grep -RHE '^[[:space:]]*options[[:space:]]+i915([[:space:]]|$)' /etc/modprobe.d/ 2>/dev/null || true
    grep i915.enable_psr= /proc/cmdline || true
    sudo cat /sys/module/i915/parameters/enable_psr
    ```

    記錄上方 sysfs 讀值得到的 `enable_psr` 基線：若它已經是 `0`，此試驗不會新增任何效果。在 NixOS 上，請改用 `configuration.nix` 中的 `boot.extraModprobeConfig`，不要使用 `/etc/modprobe.d`（見第 9 節標準程序）。

    僅在試驗檔案尚不存在且 PSR 尚未關閉時建立試驗檔案。此防護絕不覆寫既有檔案或懸空符號連結：

    ```bash
    trial=/etc/modprobe.d/99-hp-chell-psr-trial.conf
    psr=/sys/module/i915/parameters/enable_psr
    val="$(sudo cat "$psr" 2>/dev/null)"
    if [ -e "$trial" ] || [ -L "$trial" ]; then
      echo "STOP: $trial already exists - run the Restore block first if it is from an earlier trial, otherwise inspect or remove it by hand." >&2
      false
    elif [ ! -e "$psr" ]; then
      echo "STOP: $psr is missing - is i915 loaded? Nothing written." >&2
      false
    elif [ "$val" = 0 ]; then
      echo "STOP: enable_psr is already 0 - the trial adds nothing." >&2
      false
    elif [ -z "$val" ]; then
      echo "STOP: could not read $psr - nothing written." >&2
      false
    elif [ "$val" != -1 ] && [ "$val" != 1 ] && [ "$val" != 2 ]; then
      echo "STOP: unexpected enable_psr value '$val' - nothing written." >&2
      false
    else
      printf '%s\n' 'options i915 enable_psr=0' | sudo tee "$trial" >/dev/null &&
        sudo chmod 0644 "$trial"
    fi
    ```

    然後在放入檔案**之後**，以您的發行版產生器執行**一次**最終成功的 initramfs 重建（第 9 節標準程序；下方為 Debian/Ubuntu 範例）。僅在該重建成功時才手動重新開機，然後繼續下方的重新開機後檢查：

    ```bash
    sudo update-initramfs -u   # Debian/Ubuntu 範例——見第 9 節發行版說明
    ```

    重新開機後，請驗證試驗是否實際生效：

    ```bash
    sudo cat /sys/module/i915/parameters/enable_psr
    grep i915.enable_psr= /proc/cmdline || true
    ```

    sysfs 讀值預期為 `0`。此試驗不會改變 cmdline grep 的結果（它只設定 modprobe 選項）：cmdline 中的 `i915.enable_psr=` 值或排序較後的 modprobe 檔案可以覆寫試驗檔案，因此若 sysfs 不是 `0`，該結果無法說明 PSR 的效果——請先解決該衝突。其他檔案設定的其他 i915 參數仍會套用。

    **還原：**先確認試驗檔案內容仍是本試驗寫入的內容，再移除它：

    ```bash
    trial=/etc/modprobe.d/99-hp-chell-psr-trial.conf
    if [ "$(cat "$trial" 2>/dev/null)" = 'options i915 enable_psr=0' ]; then
      sudo rm -f "$trial"
    else
      echo "STOP: $trial is not the file this trial created - inspect it by hand." >&2
      false
    fi
    ```

    然後**再次**重建 initramfs（依第 9 節使用您的發行版產生器）。若重建失敗，此區塊可單獨重跑；僅在重建成功後才手動重新開機：

    ```bash
    if [ ! -e /etc/modprobe.d/99-hp-chell-psr-trial.conf ] && [ ! -L /etc/modprobe.d/99-hp-chell-psr-trial.conf ]; then
      sudo update-initramfs -u   # Debian/Ubuntu 範例——見第 9 節發行版說明
    else
      echo "STOP: /etc/modprobe.d/99-hp-chell-psr-trial.conf still exists - restore it first; no rebuild done." >&2
      false
    fi
    ```

    重新開機後，請與基線比對：試驗檔案必須已移除、modprobe 清單必須與開頭記錄的一致，且 sysfs 必須回到已記錄的值：

    ```bash
    sudo grep -RHE '^[[:space:]]*options[[:space:]]+i915([[:space:]]|$)' /etc/modprobe.d/ 2>/dev/null || true
    grep i915.enable_psr= /proc/cmdline || true
    sudo cat /sys/module/i915/parameters/enable_psr
    if [ ! -e /etc/modprobe.d/99-hp-chell-psr-trial.conf ] && [ ! -L /etc/modprobe.d/99-hp-chell-psr-trial.conf ]; then
      echo "trial file removed"
    else
      echo "STOP: trial file still present - the restore did not complete." >&2
      false
    fi
    ```

    **組合實驗（次要方式，不是隔離的 PSR 試驗）：**隨附設定仍可作為組合實驗使用——它另外設定 FBC/DC 與 iwlwifi（`options iwlwifi power_save=1 uapsd_disable=0`），因此任何變化都無法歸因於 PSR 本身。若要整份試用，請先備份既有的目的檔案（後綴不是 `.conf`，因此 modprobe 會忽略該備份）：手動 `install -D` 不在安裝清單的追蹤範圍內，所以 `--uninstall` 不會還原它，且備份失敗時下方不會寫入：

    ```bash
    dest=/etc/modprobe.d/99-hp-chell-power.conf
    backup="$dest.bak.$(date +%Y%m%d%H%M%S).$$"   # 記下此路徑供撤銷步驟使用
    if [ -e "$backup" ] || [ -L "$backup" ]; then
      echo "STOP: $backup already exists - not overwriting it." >&2
      false
    elif [ -e "$dest" ] || [ -L "$dest" ]; then
      if sudo cp -a "$dest" "$backup"; then
        sudo install -D -m 0644 power/modprobe.d/99-hp-chell-power.conf "$dest"
      else
        echo "STOP: backup failed - $dest left unchanged." >&2
        false
      fi
    else
      sudo install -D -m 0644 power/modprobe.d/99-hp-chell-power.conf "$dest"
    fi
    ```

    然後依第 9 節執行最終重建（下方為 Debian/Ubuntu 範例），並且僅在重建成功時才重新開機：

    ```bash
    sudo update-initramfs -u   # Debian/Ubuntu 範例——見第 9 節發行版說明
    ```

    要撤銷：還原已記錄的備份、再次重建 initramfs，並且僅在該次重建成功時才重新開機：

    ```bash
    dest=/etc/modprobe.d/99-hp-chell-power.conf
    backup="$dest.bak.<timestamp>.<pid>"   # 備份時記下的路徑
    if [ -e "$backup" ]; then
      sudo cp -a "$backup" "$dest" &&
        sudo update-initramfs -u   # Debian/Ubuntu 範例——見第 9 節發行版說明
    else
      echo "STOP: $backup not found - not touching $dest." >&2
      false
    fi
    ```

    僅在沒有備份時（目的檔案在實驗前不存在）：移除此實驗安裝的檔案。內容檢查可避免刪到其他檔案，且移除後需要自行重建：

    ```bash
    dest=/etc/modprobe.d/99-hp-chell-power.conf
    if [ "$(cat "$dest" 2>/dev/null)" = "$(cat power/modprobe.d/99-hp-chell-power.conf)" ]; then
      sudo rm -f "$dest" &&
        sudo update-initramfs -u   # Debian/Ubuntu 範例——見第 9 節發行版說明
    else
      echo "STOP: $dest does not match the shipped conf - inspect it by hand." >&2
      false
    fi
    ```

    然後僅在重建成功時才重新開機，並重跑基線 i915 清單以驗證。

    請注意 `bash ./power/install-power.sh` 還會另外嘗試安裝／啟用 `tlp`＋`thermald`（支援的發行版；見 §9）、部署 TLP 設定、上蓋 drop-in 與 WirePlumber anti-pop 規則——它改動許多變數，因此不是隔離的 PSR 試驗。其 modprobe 部署**是**在安裝清單追蹤範圍內且有備份的。

    !!! note
        隨附的 `99-hp-chell-power.conf` 只是省略了上游已移除（>= 7.0）的
        `iwlwifi d0i3_disable` 選項——請勿重新加入。安裝器在所有 kernel 上都原封不動複製該檔，沒有依 kernel 條件移除的邏輯（見該檔註解標頭）。
* **若 `enable_psr=0` 後面板仍黑**：在 `/etc/environment` 試
  `MUTTER_DEBUG_FORCE_KMS_MODE=simple`（隔離 atomic-KMS resume 路徑，見
  drm/i915/kernel#16825），或用 `busctl monitor org.gnome.SettingsDaemon.Power` 監看
  是否有 resume 後再度關閉螢幕的事件
  （可證實使用者層再黑畫面假說）。回報至 GNOME/mutter#4111。

---

## 📌 其他

* **安裝被拒絕：「refusing to mutate unverified hardware」**：#42 DMI 閘門會阻擋系統變更，除非偵測到精確層級的 Chell DMI（`product_name` 為 Chell（任何廠商），或 `HP Chromebook 13 G1` 且廠商為 HP 家族錨定變體（包含 `HP`／`Hewlett-Packard` 前綴變體）；僅當 product 為空或泛用值時才以 board 判斷）；相關的 Lars／Glados 硬體（鍵盤除外）會被阻擋（見下）；診斷（`--check`）與解除安裝／還原仍可使用。若刻意要在其他機器上使用裝置專屬設定，請改用 `--allow-unverified` 或 `CROS_ENABLEMENT_ALLOW_UNVERIFIED=1`（例如 `bash setup.sh --all --allow-unverified`）。在精確層級之外，只安裝鍵盤時，僅當 `sys_vendor`＋`product_name` 符合已出貨 hwdb 規則（Google 的 Chell／Glados／Lars／Dratini／Hatch；HP／Hewlett-Packard 的 Chell、`HP Chromebook 13 G1`、c640）才不需 opt-in——僅憑 board／family 判斷為 Lars／Glados 並不符合資格；原始 `sys_vendor`／`product_name` 的大小寫與連字號也必須符合已出貨 hwdb 規則（例如 `Lars` 而非 `lars`、`Hewlett-Packard` 須含連字號），其他拼法需 `--allow-unverified`。`CROS_DMI_DIR` 測試替身視為模擬來源（非真實 DMI 來源），執行真實安裝同樣需要 `--allow-unverified`（dry-run 預覽則可免）。請將旗標放在 `sudo` 之後（`sudo bash setup.sh --all --allow-unverified`）；`VAR=1 sudo ...` 會被預設 sudoers 的 `env_reset` 剝除（請使用旗標，或 `sudo env VAR=1 ...`，例如 `sudo env CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 bash setup.sh --all`）。
* **單一模組解除安裝後共享檔案仍存在**：若另一模組仍是擁有者，這是預期行為——rollback 會記錄 `[KEPT SHARED FILE]`（舊版單一擁有者記錄依其他 manifest 證據調和時，另有 `[MATERIALIZED CO-OWNER]`）。兩個共享檔案為 `/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf`（audio＋power）與 `/etc/modprobe.d/99-hp-chell-power.conf`（power＋graphics）。請檢查 `/var/lib/cros-enablement/install-manifest.json` 中該目標記錄的 `components` 擁有者（`bash ./scripts/backup-restore.sh --list` 若 `components` 非空會列出全部擁有者，若欄位未提供或為 `[]` 則以舊版 `component` 作為唯一擁有者），再解除安裝剩餘模組，或執行全自動 `bash ./setup.sh --uninstall` 還原／移除它。同一目標的重複有效記錄屬於損壞狀態，不會自動合併：目標查詢、驗證與寫入器會拒絕（`bash ./scripts/backup-restore.sh --list` 仍會列出重複記錄而非拒絕）；rollback 選取該目標時會保留所有重複副本、讓該次 rollback 失敗，並在本次選取的副本上加上 `_rollback_quarantine` 標記（單一模組 rollback 只標記該元件選取的副本，其他副本在各自 rollback 前不受影響）；請手動修復或隔離 manifest（見 [UNINSTALL](UNINSTALL.md)）。非空的 `components` 擁有者清單必須以舊版 `component` 欄位開頭；首位擁有者與 `component` 矛盾的記錄屬於格式錯誤／損壞狀態，驗證、讀取器、寫入器與全域服務／群組／移除預檢會拒絕（`bash ./scripts/backup-restore.sh --list` 會將首位擁有者不符標示為不可信），rollback 會逐筆隔離／保留（依舊版 `component` 或 `all` 歸屬），dry-run 則逐筆預覽（見 [UNINSTALL](UNINSTALL.md)）。
* **`fix-graphics.sh` 在沒有已驗證的服務狀態基線時拒絕啟用 CDCLK 服務**：安裝器會在寫入 unit 後執行 `systemctl daemon-reload`、擷取 unit 先前的啟用／運作狀態，並在啟用前確認 install manifest 中存在可用且符合的服務狀態記錄。以下情況會 fail-fast——以非零狀態結束且不印出成功訊息：reload 失敗；`manifest_add_service` 失敗（例如 manifest 全域驗證拒絕不相關的格式錯誤 `components` 記錄、存在符合但格式錯誤或重複的服務記錄、systemctl 查詢狀態無法判定，或服務記錄寫入失敗；會記錄 `Could not record chell-cdclk-fix.service state in the install manifest ...`，manifest 無法讀取時可能在更早的 manifest 存取階段以不同錯誤中止）；擷取後檢查回報符合的記錄缺失或不可用；或 `systemctl enable` 失敗／看不到已安裝的 unit（`Failed to enable chell-cdclk-fix.service ...`）。reload 與 enable 失敗時的 `systemctl` stderr 都會保留。這是應用層政策，而非 systemd 全域保證：安裝器不會在沒有已儲存基線時呼叫 `systemctl enable`，讓 rollback 能還原先前的狀態；但失敗的 `systemctl enable` 並非交易式操作，可能已部分變更該 unit 的啟用狀態，重跑會沿用已儲存的基線（首次記錄優先）。請先修正上方印出的 manifest／unit／systemd 錯誤，於已開機且 systemd 正常的系統重跑 `bash ./scripts/fix-graphics.sh`——一般重跑會在 unit 檔案、服務記錄或啟用狀態缺少時重新進入服務步驟，`bash ./scripts/fix-graphics.sh --install-service` 則明確執行相同步驟。離線／chroot 環境情況不一：狀態查詢或 `daemon-reload` 可能不可用，因此擷取通常會快速失敗，但經由檔案系統的啟用仍可能依環境而成功；安裝器會中止，而不會在沒有已擷取基線時啟用，請於首次開機且 systemd 正常運作後完成服務步驟，且在安裝器記錄基線前不要手動啟用該 unit。在腳本／unit 檔案寫入後才發生的失敗（reload、服務狀態擷取、記錄驗證或啟用）會使它們保持已記錄，因此先一般重跑即為正常復原方式（寫入前的預檢失敗不會）；若之後某個腳本／unit 檔案在 manifest 仍存在時已無記錄，解除安裝會保留該檔案（見 [UNINSTALL](UNINSTALL.md)）。解除安裝也會對舊版 manifest（有已記錄且由安裝器建立的單一擁有者 unit 檔案 `was_existing: false` 但沒有符合服務記錄）與真正沒有 manifest 的舊版殘留執行確認式 `systemctl disable`／`stop`（必須確認 disabled／absent 且 inactive／absent，並保留 `systemctl` stderr）；失敗、狀態未知，或服務／記錄格式錯誤、重複、不明確時，會保留檔案、記錄與 pending marker 並以非零狀態結束（marker 以原子方式更新，非一般檔案或 symlink 的 marker 路徑會在 rollback 前被拒絕）。#42 硬體閘門仍適用於這些安裝路徑（診斷／執行期與解除安裝仍可使用）；覆寫它必須明確使用 `--allow-unverified` 旗標或 `CROS_ENABLEMENT_ALLOW_UNVERIFIED=1`。
* **找不到 Wi-Fi 7265**：`lspci -k | grep 7265` → 應綁定 `iwlwifi`；斷線後以 `sudo modprobe -r iwlmvm iwlwifi && sudo modprobe iwlmvm` 重載，或直接重新開機。
* **指紋辨識**：HP Chromebook 13 G1 無指紋感測器（見
  [COMPATIBILITY.md](COMPATIBILITY.md)）；本 repo 未提供指紋安裝器，c640 專屬的
  指紋文件與程式碼不適用於 Chell。
* **更多**：見 [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md)。
