<!-- markdownlint-disable MD013 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# ❄️ NixOS 宣告式配置指南

NixOS 採用不可變（Immutable）與純宣告式（Declarative）系統架構，請將以下設定整合至您的 `/etc/nixos/configuration.nix` 或 Nix Flake。

---

## 1. 硬體設定範例 (`hp-chromebook-13-g1.nix` – Chell)

套用範例前，請將本儲存庫的 `keyboard/90-chromebook-keyboard.hwdb` 複製到 Nix 模組旁。相對路徑以該模組為基準。若使用 Git 管理的 Nix flake，請在重新建置前先對該模組與 hwdb 檔案執行 `git add`，並在需要可重現 flake 時一併 commit。

```nix
{ config, pkgs, ... }:

{
  # 1. 啟用音訊伺服器 (PipeWire + WirePlumber)
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };
  hardware.pulseaudio.enable = false;
  security.rtkit.enable = true;

  # 2. 啟用 Intel AVS 韌體（Chell 使用 snd_soc_avs，不是 SOF）
  hardware.firmware = [ pkgs.linux-firmware ];

  # 3. 鍵盤頂排映射 (udev hwdb)
  services.udev.extraHwdb = builtins.readFile ./90-chromebook-keyboard.hwdb;

  # 4. S0ix 睡眠與電源管理
  boot.kernelParams = [ "pcie_aspm=force" ];
  services.logind = {
    lidSwitch = "suspend";
    lidSwitchExternalPower = "suspend";
  };
}
```
