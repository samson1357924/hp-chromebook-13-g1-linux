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
sudo apt install -y pipewire wireplumber alsa-ucm-conf alsa-utils

# Ubuntu only
sudo apt install -y linux-firmware
```

> [!NOTE]
> Chell（HP Chromebook 13 G1）使用 Intel AVS（`snd_soc_avs`），不是 SOF。
> Ubuntu 的音訊韌體位於 `linux-firmware` 提供的 `/lib/firmware/intel/avs/`；請勿為音訊安裝 `firmware-sof-signed`。

### (2) 部署音訊 UCM 配置

```bash
sudo bash ./audio/install-audio.sh --install
# 驗證 AVS 模組/韌體、UCM fallback 與 PCM 索引（,1／,2 -> ,0）、mixer 解 mute、WirePlumber 優先級。
bash ./audio/diagnose-audio.sh
```

### (3) 部署鍵盤頂排映射

```bash
sudo cp keyboard/90-chromebook-keyboard.hwdb /etc/udev/hwdb.d/
sudo systemd-hwdb update
sudo udevadm trigger --subsystem-match=input
```
