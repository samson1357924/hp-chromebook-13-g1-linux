<!-- markdownlint-disable MD013 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🐧 Ubuntu & Debian 專屬配置指南

適用發行版：**Ubuntu 22.04 / 24.04 / 26.04 LTS**, **Debian 12 (Bookworm) / 13 (Trixie)**, **Linux Mint**, **Pop!_OS**。

---

## 1. 快速自動安裝

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git
cd hp-chromebook-13-g1-linux
chmod +x setup.sh
./setup.sh --all
```

---

## 2. 手動分步指南 (透明可審查)

### (1) 安裝套件依賴

```bash
sudo apt update
sudo apt install -y pipewire wireplumber alsa-ucm-conf alsa-utils python3

# 只執行適用於你的發行版的那一行：
# Ubuntu / Linux Mint / Pop!_OS only
sudo apt install -y linux-firmware

# Debian 13 (Trixie) only — requires the non-free-firmware component
sudo apt install -y firmware-intel-sound

# Debian 12 (Bookworm): the base version lacks AVS firmware, so install
# the bookworm-backports version with a compatible kernel, then verify
# that intel/avs/skl/ is present
sudo apt install -y -t bookworm-backports firmware-intel-sound
```

> [!NOTE]
> Chell（HP Chromebook 13 G1）使用 Intel AVS（`snd_soc_avs`），不是 SOF。
> Ubuntu、Linux Mint 與 Pop!_OS 的音訊韌體是 `linux-firmware` 提供的 `/lib/firmware/intel/avs/`；
> Debian 則是 `firmware-intel-sound`；請勿為音訊安裝 `firmware-sof-signed`。
> Debian 12（Bookworm）基礎儲存庫的該套件不含 AVS 韌體：請使用
> bookworm-backports 版本並搭配相容的內核，再確認 `intel/avs/skl/` 已存在。
> 若 `apt` 回報找不到 `firmware-intel-sound`，請先在你的 APT 來源中啟用
> `non-free-firmware` 元件（Debian 12 以上），Debian 12 還需啟用
> `bookworm-backports` 套件系列，之後重新執行 `sudo apt update` 與安裝指令。

### (2) 部署音訊 UCM 配置

```bash
sudo bash ./audio/install-audio.sh --install
# 檢查 AVS 模組/韌體；套用 UCM fallback、PCM 索引（,1／,2 -> ,0）、SSM4567 BootSequence 255 -> 191、mixer 解 mute、WirePlumber 優先級。
bash ./audio/diagnose-audio.sh
```

### (3) 部署鍵盤頂排映射

```bash
sudo cp keyboard/90-chromebook-keyboard.hwdb /etc/udev/hwdb.d/
sudo systemd-hwdb update
sudo udevadm trigger --subsystem-match=input
```
