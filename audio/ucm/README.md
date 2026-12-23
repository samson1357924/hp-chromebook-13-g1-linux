<!-- markdownlint-disable MD013 -->

# UCM for HP Chromebook 13 G1 (Chell)

Chell 使用 **Intel AVS**，由發行版 `alsa-ucm-conf` 原生提供 UCM：

- `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf`（喇叭）
- `Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0.conf`（耳機）
- `Intel/avs/avs_dmic/DMIC-2ch.conf`（DMIC）
- `Intel/avs/hdaudioB0D2/hdaudioB0D2.conf`（HDMI）

**本倉庫不再鏡像 `sof-rt5682` UCM**（舊 CometLake 鏡像已移除）。`audio/install-audio.sh` 的職責是**就地修補**發行版 UCM 的已知缺陷，而非重新分發 UCM：

1. **fallback symlink 缺失**：`alsa-lib` 僅搜尋 `conf.d/${Driver}/${CardLongName}.conf` 與 `conf.d/${Driver}/${Driver}.conf`；發行版只提供舊 DMI 名稱 `Hewlett_Packard-Chell-1.0.conf`，缺少新卡名的 `AVS I2S SSM4567.conf` / `avs_ssm4567.conf` 等，缺失時 `alsaucm -c hw:SSM4567 dump text` 報 `-2`。
2. **PCM device 索引錯誤（kernel >= 6.16 迴歸）**：舊模板的播放索引為 `hw:${CardId},1`（SSM4567/NAU8825，NAU8825 的擷取同為 `,1`），DMIC 擷取為 `hw:${CardId},2`；但 kernel >= 6.16（commit `1581d5c`、`25293be`）把 FE PCM 重新編號：SSM4567/NAU8825/DMIC 僅剩 `hw:${CardId},0` 存在（HDMI 卡仍保有 device `0`-`2`）。索引不符時 PipeWire ACP 無法建立 HiFi profile，卡片只剩 `off`/`pro-audio`，最終只剩靜音的 `Dummy Output`（auto_null）。安裝腳本以邊界安全的 sed 同時把 `,1`、`,2` 改為 `,0`（不誤改 `,10`／`,12`／`,20`）。
3. **SSM4567 BootSequence codec 增益過高**：發行版頂層檔案 `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf`（不是 `*-HiFi.conf`）的 `BootSequence` 會把 Left/Right Master Playback Volume 設為 `255`（+24.00 dB）；依 ALSA UCM 文件語意，`BootSequence` 會在**初始音效卡設定／`alsactl init`** 且沒有已儲存狀態或重新初始化時執行（寫入 `/var/lib/alsa/asound.state`；狀態存在後，`alsactl restore` 會還原已儲存值而非重跑 `BootSequence`，與每次開機／init 均無條件執行的 `FixedBootSequence`（即使已有儲存狀態）、verb `EnableSequence` 及即時 mixer 值不同；注意 `install_audio` 本身會在 `fix_mixers()` 前執行 `alsactl init`），覆蓋安裝時即時 mixer 設定的 `191`（`0 dB`，與 live `fix_mixers` 同值）。GNOME 第一步 6%（DSP 端 -24 dB）與 +24 dB 淨增益約 0 dB（滿刻度輸入時輸出 0 dBFS），第一步即近滿刻度、更高步會削波。安裝腳本在該 canonical 檔案（絕不經由 `conf.d` symlink；對 symlink、非一般檔案、不可讀、空檔、二進位或格式錯誤檔案 fail-closed 拒絕修改；以 `python3 -I` 嚴格解析頂層 `BootSequence`，並以原子置換 `mv -fT` + 盡力而為的目錄 `fsync` + TOCTOU fingerprint 檢查）就地將 `255` 修補為 `191`。範圍刻意僅限 SSM4567 喇叭：NAU8825 Mic `255` 與 Headphone `63`（0 dB 上限）均未修改、屬刻意保留。

注意事項：

- `alsaucm -c hw:SSM4567 dump text` 成功（exit 0、顯示 `Verb.HiFi`）**不代表** profile 可用：alsa-lib 只解析檔案、不會開啟 PCM，仍可能因裝置不存在而建構失敗。
- **`alsa-ucm-conf` 套件更新會覆寫** `Intel/avs/**-HiFi.conf` 的修補，索引回到 `,1`／`,2`，`Dummy Output` 症狀重現；更新也可能將頂層 `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` 的 BootSequence Master 還原為 `255`，第一段音量重新變得近滿刻度。更新後請重跑 `sudo ./audio/install-audio.sh --install` 同時重新修補兩者。`audio/install-audio.sh --check` 與 `audio/diagnose-audio.sh` 會對 BootSequence／即時 `255` 明確警告。

修補由 `install-audio.sh` 透過 `backup_file_manifest_aware` 備份後執行：**經本腳本修補的檔案**（包含 SSM4567 頂層 conf 的 BootSequence `255` -> `191`）可經 `install-audio.sh --uninstall`／rollback 還原原始發行版檔案。對 SSM4567 頂層 conf 而言：套件升級將 Master 還原為 `255` 後重跑安裝器會先以 force 刷新備份基線再修補；若較新套件直接提供內容不同的原生 `191`，重跑 `--install` 會偵測差異並刷新基線以便 `--uninstall` 保留新檔而非還原過期的 `255` 備份（若*未*先重跑 `--install` 就直接 `--uninstall`，仍會還原先前紀錄的基線）；若檔案仍與安裝器修補後的原版完全一致，重跑為 no-op 並保留原始 `255` 備份。若頂層 conf 缺失、為 symlink、非一般檔案、不可讀、空檔、二進位或格式錯誤，安裝器會 fail-closed 中止且不修改檔案（並列出已套用步驟、指引先 `--uninstall`，必要時重新安裝 `alsa-ucm-conf` 後再重試）。以手動方式或舊版腳本留下的修補可能沒有備份（例如 DMIC 的 HiFi 檔），這類檔案請改用 `sudo apt install --reinstall alsa-ucm-conf` 還原。

驗證：

```bash
# 索引檢查（無輸出 = 正確；與 diagnose-audio.sh 相同的邊界安全規則）
grep -RE 'hw:\$\{CardId\},[12]([^0-9]|$)' /usr/share/alsa/ucm2/Intel/avs/avs_{ssm4567,nau8825,dmic}/*-HiFi.conf
# BootSequence 檢查（應為 191；255 = +24 dB，未修補或已被套件更新還原）
grep -E "(Left|Right) Master Playback Volume" /usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf
amixer -cSSM4567 cget name='Left Master Playback Volume'   # 期望 values=191
amixer -cSSM4567 cget name='Right Master Playback Volume'  # 期望 values=191
# UCM 解析（必要條件）
alsaucm -c hw:SSM4567 dump text | grep -q "Verb.HiFi" && echo "UCM OK"
alsaucm -c hw:NAU8825 dump text | grep -q "Verb.HiFi" && echo "UCM OK"
# 實際可用性（充分條件）：sink 必須存在，且 device 0 可開啟
aplay -l | grep -A2 SSM4567
wpctl status | sed -n '/Sinks:/,/Sources:/p'
```
