# 🐧 Arch Linux & EndeavourOS Configuration Guide

Applies to: **Arch Linux**, **EndeavourOS**, **CachyOS**, **Manjaro**.

---

## 1. Quick Automated Installation

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git
cd hp-chromebook-13-g1-linux
chmod +x setup.sh
./setup.sh --all
```

---

## 2. Manual Step-by-Step Setup

### (1) Install Package Dependencies

```bash
sudo pacman -S --needed linux-firmware pipewire pipewire-pulse \
                        wireplumber alsa-ucm-conf alsa-utils python
```

> [!NOTE]
> Chell (HP Chromebook 13 G1) uses Intel AVS (`snd_soc_avs`), not SOF.
> Audio firmware is `/lib/firmware/intel/avs/` from `linux-firmware`;
> do not install `sof-firmware` for audio.

### (2) Deploy Audio UCM Configuration

```bash
sudo bash ./audio/install-audio.sh --install
# Checks AVS modules/firmware; applies UCM fallbacks, PCM indices (,1/,2 -> ,0), SSM4567 BootSequence 255 -> 191, mixer unmute, WirePlumber priority.
bash ./audio/diagnose-audio.sh
```

### (3) Deploy Keyboard Top-Row Mapping

```bash
sudo cp keyboard/90-chromebook-keyboard.hwdb /etc/udev/hwdb.d/
sudo systemd-hwdb update
sudo udevadm trigger --subsystem-match=input
```
