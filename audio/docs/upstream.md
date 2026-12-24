<!-- markdownlint-disable MD013 -->

# Upstream Status & Contributor Actions (Chell AVS)

## 1. Platform

* **Driver**: Intel AVS (`CONFIG_SND_SOC_INTEL_AVS=m`) - in-kernel since 5.18, recommended 6.5+.
* **Firmware**: `linux-firmware` `/lib/firmware/intel/avs/` + `skl/dsp_basefw.bin.zst` (DSP) + `*-tplg.bin.zst` (topology); Chell runs `fw_version 9.21.0.4899` (verified 2026-10-19).
* **UCM**: `alsa-ucm-conf` ships AVS configurations under `Intel/avs/avs_{ssm4567,nau8825,dmic}/` + `hdaudioB0D2/`. This repo does **not** mirror SOF UCM; it patches the distro files in place (`conf.d` fallbacks + PCM indices + SSM4567 BootSequence Master `255` -> `191` in the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf`).

## 2. Known-Good Environment Table

| Environment | alsa-ucm-conf | pipewire | wireplumber | AVS fw | Result |
|---|---|---|---|---|---|
| Ubuntu 26.04 LTS (this repo, verified 2026-08-27) | 1.2.15 (ships AVS, but conf.d fallbacks added by `install-audio.sh`) + 50-avs-chell.conf | 1.6.2 | 0.5.13 | skl/dsp_basefw.bin.zst | Speakers (SSM4567) + Headphones (NAU8825) + DMIC working |
| Ubuntu 26.04.1 (this repo, verified 2026-10-19, kernel 7.0.0-38-generic) | 1.2.15.3-1ubuntu1.7 patched by `install-audio.sh` (conf.d symlinks + `hw:${CardId},1\|,2` -> `,0`) | 1.6.2 | 0.5.13 | 9.21.0.4899 | Speakers (SSM4567) + DMIC verified (speakers audible, mic captured speech); headphones not re-tested; `obsolete_card_names` alternative untested here |
| Ubuntu 26.04 stock (no patch) | 1.2.15 (no conf.d fallbacks, no PCM index fix, no priority) | 1.6.2 | 0.5.13 | same | kernel >= 6.16: HiFi profile fails, only `Dummy Output`; older kernels: HDMI hijacks default, DSP 0 mute |

* BootSequence gain patch (separate from the verified rows above): SSM4567 BootSequence Master `255` -> `191` patch added 2026-12-22 (issue #90, hardened in PR #91), covered by hermetic tests only; on-hardware verification pending — not hardware-verified.

Add rows with tester + date as new versions are validated.

## 3. Kernel >= 6.16: AVS Card Rename + PCM Renumbering

* [`1581d5c`](https://github.com/torvalds/linux/commit/1581d5c68208) - "ASoC: Intel: avs: boards: Add Kconfig option for obsolete card names" (module parameter `snd-soc-avs.obsolete_card_names`).
* [`25293be`](https://github.com/torvalds/linux/commit/25293be4a778) - "ASoC: Intel: avs: Update machine board card names": new names (driver `avs_ssm4567`, long name `AVS I2S SSM4567`, `AVS I2S NAU8825`, `AVS DMIC`, `AVS HDMI`) and front-end PCM renumbering - the PCM device number now follows the topology-provided DAI-link `pcm_id` (enabled by `use_dai_pcm_id`; `drv->use_dai_pcm_id = !obsolete_card_names` in `sound/soc/intel/avs/pcm.c`), leaving device `0` only on SSM4567/NAU8825/DMIC; the HDMI card keeps devices `0`-`2`.
* Legacy SKL removal in 6.12: driver [`a882f4d`](https://github.com/torvalds/linux/commit/a882f4d750ee); old `skl_nau88l25_ssm4567` board [`4dbf2f9`](https://github.com/torvalds/linux/commit/4dbf2f9a725d). AVS is the only supported path on Chell.
* Consequence for userspace: UCM written for the old DMI names and `,1`/`,2` PCM numbers no longer matches. Ubuntu 26.04 ships only the old-style UCM, so the ACP HiFi profile fails and PipeWire falls back to `Dummy Output`.
* Upstream UCM: [alsa-ucm-conf PR #571 "Intel: avs: Add new UCMs after recent kernel work"](https://github.com/alsa-project/alsa-ucm-conf/pull/571) adds the new-style UCMs - **still open (not merged) as of 2026-10**.

## 4. Alternative: `obsolete_card_names=1` (Community Workaround)

The chrultrabook community (e.g. `WeirdTreeThing/chromebook-linux-audio`, commit [`bef11f50`](https://github.com/WeirdTreeThing/chromebook-linux-audio/commit/bef11f50)) restores the old card names and PCM numbering instead of patching UCM:

```text
options snd-intel-dspcfg dsp_driver=4     # force AVS (4)
options snd-soc-avs obsolete_card_names=1 # old card names + PCM numbering
```

The repo's UCM patches must be reverted first - the restored old numbering expects the stock `,1`/`,2` indices:

1. Restore the stock UCM files: `sudo apt install --reinstall alsa-ucm-conf`, or copy the originals back from the installer's backups (`/var/backups/cros-enablement/<timestamp>/usr/share/alsa/ucm2/...`; the installer saves every file before patching it). Note: backups exist only for files this installer patched - patches applied by hand or by older runs (e.g. the DMIC HiFi files on this project's reference machine) may have no backup and need the reinstall.
2. *Before* `obsolete_card_names=1` is active/rebooted: if `--uninstall` was used, it also removed the WirePlumber configs; restore them manually instead of re-running the installer now: copy `audio/wireplumber/50-avs-chell.conf` and `power/wireplumber/50-disable-suspend.conf` to `/etc/wireplumber/wireplumber.conf.d/` (running the installer while new numbering is still active would re-apply the PCM index patches and break this route).
3. Create `/etc/modprobe.d/99-avs-obsolete-names.conf` with the two `options` lines above.
4. Reboot (module parameters are read at load time).
5. Verify: `cat /proc/asound/cards` shows the old card name (`avs_ssm4567`, no `AVS I2S` prefix), `aplay -l` shows the stock numbering again (device `1` for SSM4567/NAU8825; DMIC capture at device `2`) and `wpctl status` exposes the speaker sink.
6. Optional (post-reboot, once `obsolete_card_names=1` is active): to apply the SSM4567 `BootSequence` `255` -> `191` gain patch on this route, re-run `sudo ./audio/install-audio.sh --install`. In legacy numbering mode the installer leaves the stock `,1`/`,2` PCM indices untouched and patches the `BootSequence` gain (while also ensuring `conf.d` fallbacks, WirePlumber configs, and mixers are deployed). Note: the scripts now resolve ALSA card IDs by exact driver name (`avs_ssm4567`, etc.) instead of hardcoding `-cSSM4567`, while real-machine confirmation under `obsolete_card_names=1` remains pending; verify the actual card ID in `/proc/asound/cards`.
7. To switch back to the repo's patched-UCM route: delete the drop-in, reboot, then re-apply the repo patches following the install steps in [../README.md](../README.md).

Required `conf.d` entries (non-HP DMI): with `obsolete_card_names=1` the UCM lookup long name is the DMI-derived name (`Google-Chell-1.0` on this project's units), and the stock package ships no matching file - the Chell entries use the HP-derived name `Hewlett_Packard-Chell-1.0.conf`. The lookup entry points are therefore the installer's driver-name fallback symlinks, one per DMI-named card (SSM4567, NAU8825, DMIC); `--uninstall` removes the ones it created, so recreate any that are missing:

```bash
sudo mkdir -p /usr/share/alsa/ucm2/conf.d/avs_ssm4567 /usr/share/alsa/ucm2/conf.d/avs_nau8825 /usr/share/alsa/ucm2/conf.d/avs_dmic
sudo ln -sf ../../Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf /usr/share/alsa/ucm2/conf.d/avs_ssm4567/avs_ssm4567.conf
sudo ln -sf ../../Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0.conf /usr/share/alsa/ucm2/conf.d/avs_nau8825/avs_nau8825.conf
sudo ln -sf ../../Intel/avs/avs_dmic/DMIC-2ch.conf /usr/share/alsa/ucm2/conf.d/avs_dmic/avs_dmic.conf
```

The HDMI card needs no extra entry on this route: with obsolete names its driver name is the codec device name (e.g. `hdaudioB0D2`) and the stock package already ships the matching `conf.d/hdaudioB0D2/hdaudioB0D2.conf`; the installer's `avs_hdaudio` fallback belongs to the default (new-name) route.

HP-DMI units match the shipped `Hewlett_Packard-Chell-1.0.conf` directly and need no extra symlink.

Trade-offs:

| Approach | Advantages | Drawbacks |
|---|---|---|
| Patched UCM (this repo) | Matches the upstream direction (new names, device `0`); no reboot needed; keeps the new topology expectations | Modifies distro files in place; `alsa-ucm-conf` updates overwrite the PCM-index patches and may revert the top-level SSM4567 `Hewlett_Packard-Chell-1.0.conf` BootSequence Master to `255` (re-run the installer, which refreshes the backup baseline and restores `191`; when a newer package ships verified native `191` — including byte-identical upgrades detected via `bootsequence_pkg_id` + `ssm4567_bootsequence_pkg_matches_shipped` — re-running `--install` refreshes the baseline so `--uninstall` preserves it instead of restoring an outdated `255` backup, whereas `rec_pkg != cur_pkg` mismatches or indeterminate checks keep the existing backup baseline and warn not to run `--uninstall` directly; running `--uninstall` without re-running `--install` first still restores the previously recorded baseline; an unchanged installer-patched file at the same package version is a no-op with no new backup) |
| `obsolete_card_names=1` | No PCM-index patching (fallback covers only PCM numbering; the BootSequence gain patch still applies on this route — once `obsolete_card_names=1` is active post-reboot, the installer leaves stock `,1`/`,2` untouched and patches the gain); survives `alsa-ucm-conf` updates for PCM numbering | Deprecated kernel option ("obsolete"; upstream has not announced a removal timeline); requires a reboot; conflicts with the repo's PCM-index patches (revert them before rebooting into legacy mode, though BootSequence gain patching still applies post-reboot); driver-keyed `avs_ssm4567` card-ID resolution is implemented, but real-machine `obsolete_card_names=1` confirmation remains pending |

## 5. Upstream History (for reference)

* Old C640 platform used SOF `sofrt5682` with the `WeirdTreeThing/alsa-ucm-conf-cros` mirror - **not applicable to Chell**.
* Chell AVS support is upstream in kernel and alsa-ucm-conf; this repo's role is **patching gaps** (`conf.d` symlinks + PCM index + SSM4567 BootSequence gain `255` -> `191` + WirePlumber priority), not forking UCM.
* Upstream UCM after the kernel rework is pending in PR #571 (open as of 2026-10); until it ships, distro UCM needs the PCM index patches or the `obsolete_card_names` fallback — the fallback covers only PCM numbering; the BootSequence gain patch still applies on that route (once active post-reboot with stock `,1`/`,2`, the installer patches the gain; note that `legacy` + already-patched `,0` aborts at the PCM step first), otherwise speakers remain +24 dB.

## 6. Contributor Checklist

* [ ] Verify `CONFIG_SND_SOC_INTEL_AVS` enabled in distro kernel (`grep AVS /boot/config-$(uname -r)`)
* [ ] Track `alsa-ucm-conf` AVS updates: when PR #571 (or an equivalent) ships, the PCM index patches become a no-op; check whether the shipped SSM4567 BootSequence Master is already `191` (no-op for untracked native-`191` or an exact installer-patched copy at the same package version; verified native-`191` over a tracked file — including byte-identical upgrades confirmed via `bootsequence_pkg_id` + `ssm4567_bootsequence_pkg_matches_shipped` — refreshes the backup baseline without modifying the target, while `rec_pkg != cur_pkg` mismatches or indeterminate checks keep the existing backup baseline and warn not to run `--uninstall` directly) and track removal of `obsolete_card_names`
* [ ] Re-run `install-audio.sh` after `alsa-ucm-conf` package updates (upgrades overwrite the patched HiFi files and may revert the top-level SSM4567 `Hewlett_Packard-Chell-1.0.conf` BootSequence to `255`; re-running restores `191`)
* [ ] Test after OS/kernel upgrades, update the Known-Good table
* [ ] Report AVS topology/UCM issues to `alsa-ucm-conf` or kernel `sound/soc/intel/avs`

## 7. Related

* Root cause: [root-cause.md](root-cause.md) - Diagnostics SOP: [diagnostics.md](diagnostics.md) - Install: [../README.md](../README.md)
