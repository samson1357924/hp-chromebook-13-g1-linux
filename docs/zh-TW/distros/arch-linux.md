<!-- markdownlint-disable MD013 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🐧 Arch Linux & EndeavourOS 專屬配置指南

適用發行版：**Arch Linux**, **EndeavourOS**, **CachyOS**, **Manjaro**。

---

## 1. 快速自動安裝

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git
cd hp-chromebook-13-g1-linux
chmod +x setup.sh
./setup.sh --all
```

---

## 2. 手動分步設定

### (1) 安裝套件依賴

```bash
sudo pacman -S --needed linux-firmware pipewire pipewire-pulse \
                        wireplumber alsa-ucm-conf alsa-utils python
```

> [!NOTE]
> Chell（HP Chromebook 13 G1）使用 Intel AVS（`snd_soc_avs`），不是 SOF。
> 音訊韌體是 `linux-firmware` 提供的 `/lib/firmware/intel/avs/`；請勿為音訊安裝 `sof-firmware`。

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
