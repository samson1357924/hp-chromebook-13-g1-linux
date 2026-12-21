<!-- markdownlint-disable MD013 -->

# ❄️ NixOS Declarative Configuration Guide

NixOS uses an immutable and purely declarative system architecture. Integrate
the following settings into your `/etc/nixos/configuration.nix` or Nix Flake.

---

## 1. Example Hardware Configuration (`hp-chromebook-13-g1.nix` – Chell)

Copy `keyboard/90-chromebook-keyboard.hwdb` from this repository beside the Nix module before applying the example. The relative path is resolved from that module. For Git-backed flakes, `git add` the module and hwdb file (and commit them if you need reproducible flakes) before rebuilding.

```nix
{ config, pkgs, ... }:

{
  # 1. Enable the audio server (PipeWire + WirePlumber)
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };
  hardware.pulseaudio.enable = false;
  security.rtkit.enable = true;

  # 2. Enable Intel AVS firmware (Chell uses snd_soc_avs, not SOF)
  hardware.firmware = [ pkgs.linux-firmware ];

  # 3. Keyboard top-row mapping (udev hwdb)
  services.udev.extraHwdb = builtins.readFile ./90-chromebook-keyboard.hwdb;

  # 4. S0ix sleep and power management
  boot.kernelParams = [ "pcie_aspm=force" ];
  services.logind = {
    lidSwitch = "suspend";
    lidSwitchExternalPower = "suspend";
  };
}
```
