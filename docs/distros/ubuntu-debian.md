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
sudo apt install -y pipewire wireplumber alsa-ucm-conf alsa-utils python3

# Run only the line for your distro:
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
> Chell (HP Chromebook 13 G1) uses Intel AVS (`snd_soc_avs`), not SOF.
> On Ubuntu, Linux Mint and Pop!_OS, audio firmware is `/lib/firmware/intel/avs/` from `linux-firmware`;
> on Debian it is from `firmware-intel-sound`; do not install `firmware-sof-signed` for audio.
> Debian 12 (Bookworm) base does not ship AVS firmware in that package: use the
> bookworm-backports version with a compatible kernel, then verify `intel/avs/skl/` is present.
> If `apt` reports that `firmware-intel-sound` cannot be located, first enable the
> `non-free-firmware` component (Debian 12+) and, on Debian 12, the
> `bookworm-backports` suite in your APT sources, then re-run `sudo apt update` and the install command.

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
