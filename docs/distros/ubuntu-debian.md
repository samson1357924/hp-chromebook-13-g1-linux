# 🐧 Ubuntu & Debian Configuration Guide

Applies to: **Ubuntu 22.04 / 24.04 / 26.04 LTS**, **Debian 12 (Bookworm) / 13 (Trixie)**, **Linux Mint**, **Pop!_OS**.

---

## 1. Quick Automated Installation

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git
cd hp-chromebook-13-g1-linux
chmod +x setup.sh
./setup.sh --all
```

---

## 2. Manual Step-by-Step Guide (Transparent and Auditable)

### (1) Install Package Dependencies

```bash
sudo apt update
sudo apt install -y pipewire wireplumber alsa-ucm-conf alsa-utils

# Ubuntu only
sudo apt install -y linux-firmware
```

> [!NOTE]
> Chell (HP Chromebook 13 G1) uses Intel AVS (`snd_soc_avs`), not SOF.
> On Ubuntu, audio firmware is `/lib/firmware/intel/avs/` from `linux-firmware`;
> do not install `firmware-sof-signed` for audio.

### (2) Deploy Audio UCM Configuration

```bash
sudo bash ./audio/install-audio.sh --install
# Verifies AVS modules/firmware, UCM fallbacks + PCM indices (,1/,2 -> ,0), mixer unmute, WirePlumber priority.
bash ./audio/diagnose-audio.sh
```

### (3) Deploy Keyboard Top-Row Mapping

```bash
sudo cp keyboard/90-chromebook-keyboard.hwdb /etc/udev/hwdb.d/
sudo systemd-hwdb update
sudo udevadm trigger --subsystem-match=input
```
