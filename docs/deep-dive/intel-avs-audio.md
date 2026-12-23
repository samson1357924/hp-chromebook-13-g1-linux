<!-- markdownlint-disable MD013 -->

# Intel AVS Audio on Chell (SSM4567/NAU8825)

This device uses **Intel AVS** (`snd_soc_avs`), not SOF. See the [Audio README](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/README.md), [Root Cause](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/root-cause.md) and [Upstream Status](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/upstream.md) for the full write-up.

## Cards & Routing

- Cards (use ALSA IDs, card numbers are non-deterministic): `avs_ssm4567` (Speakers `hw:SSM4567`), `avs_nau8825` (Headphones `hw:NAU8825`), `avs_dmic` (Mic `hw:DMIC`), `avs_hdaudio` (HDMI `hw:HDMI`) — SSM4567/NAU8825/DMIC expose PCM device `0` only; `avs_hdaudio` keeps devices `0`-`2` (HDMI1-HDMI3).
- UCM: the distro `alsa-ucm-conf` is patched in place by `audio/install-audio.sh` (`conf.d` fallback symlinks + PCM indices `,1`/`,2` -> `,0` + SSM4567 BootSequence Master `255` -> `191` in the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` + mixers); Chell never needs SOF UCM.
- WirePlumber: `50-avs-chell.conf` sets Headphones 2000 > Speakers 1500 > HDMI 500 (HDMI priority tie fix).
- Volume: the persistent knob is `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5` — on login WirePlumber restores its saved node volume (observed as low as `0.06`) and writes it to the `DSP Volume` mixer, overriding the installer value. The opposite defect also applies on the codec side: the distro SSM4567 `BootSequence` (top-level `Hewlett_Packard-Chell-1.0.conf`, not a `*-HiFi.conf`) sets Left/Right Master to `255` (+24 dB) on initial card setup / `alsactl init` when saved card state is absent or re-initialized (persisted into `/var/lib/alsa/asound.state`; once saved, `alsactl restore` restores saved values rather than re-running `BootSequence`), so a 6% first step (-24 dB at the DSP) gives net gain ≈0 dB (0 dBFS output for full-scale input) and the first step is near full-scale; the installer patches the `BootSequence` `255` -> `191` (`0 dB`, the same value it sets live) with a manifest-aware backup.

## Kernel >= 6.16: Card Rename + PCM Renumbering (why the UCM broke)

- [`25293be`](https://github.com/torvalds/linux/commit/25293be4a778) "ASoC: Intel: avs: Update machine board card names" renamed the AVS cards (driver `avs_ssm4567`, long name `AVS I2S SSM4567`, `AVS I2S NAU8825`, `AVS DMIC`, `AVS HDMI`) and renumbered the front-end PCMs: the PCM device number now follows the topology-provided DAI-link `pcm_id` (`drv->use_dai_pcm_id = !obsolete_card_names` in `sound/soc/intel/avs/pcm.c`), leaving PCM device `0` as the only device on the SSM4567/NAU8825/DMIC cards on Chell; the HDMI card (`avs_hdaudio`) keeps devices `0`-`2` (HDMI1-HDMI3).
- Distro UCM written for the old names shipped `PlaybackPCM "hw:${CardId},1"` (SSM4567/NAU8825) and `CapturePCM "hw:${CardId},2"` (DMIC). Those PCMs no longer exist (`aplay -D hw:SSM4567,1` -> ENOENT), so PipeWire's ACP backend cannot build the HiFi profile: every AVS card offers only `{off, pro-audio}` with active profile `off`, no hardware sink is created and PipeWire falls back to the silent `Dummy Output` (auto_null) — apps exit 0.
- `alsaucm -c hw:SSM4567 dump text` can still exit 0 and print `Verb.HiFi`: alsa-lib only parses the UCM text, it never opens the referenced PCM, so parsing success is **not** proof the profile works. Check `aplay -l` / `aplay -D hw:SSM4567,0` instead.

## Fix Approaches

| Approach | How | Trade-offs |
| :--- | :--- | :--- |
| Repo UCM patch (default) | `sudo ./audio/install-audio.sh --install` — `conf.d` symlinks + `,1`/`,2` -> `,0` PCM indices + SSM4567 BootSequence `255` -> `191` + mixers + WirePlumber; verify with `./audio/diagnose-audio.sh` | Matches the upstream direction (new names, device `0`); no reboot needed. Updates to `alsa-ucm-conf` overwrite the patched HiFi files and may revert the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` BootSequence Master to `255` — re-run the installer after such updates to re-patch both (`--check`/`diagnose-audio.sh` warn on `255`) |
| `obsolete_card_names=1` (PCM-numbering update-proof alternative) | Restore the stock UCM, then `options snd-intel-dspcfg dsp_driver=4` + `options snd-soc-avs obsolete_card_names=1` in `/etc/modprobe.d/` and reboot | No PCM-index patching (the fallback covers only PCM numbering; the BootSequence gain patch still applies on this route — once active post-reboot, the installer leaves stock `,1`/`,2` untouched and patches the gain), survives `alsa-ucm-conf` updates for PCM numbering; a deprecated kernel option ("obsolete"), requires a reboot, and conflicts with the repo's PCM-index patches (revert them before rebooting) |

Full steps for the alternative route: [audio/docs/upstream.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/upstream.md) §4. Upstream UCM fix: [alsa-ucm-conf PR #571 "Intel: avs: Add new UCMs after recent kernel work"](https://github.com/alsa-project/alsa-ucm-conf/pull/571) — still open (not merged) as of 2026-10.

Verified 2026-10-19 (kernel 7.0.0-38): sink `Built-in Speakers (SSM4567)`, source `Internal Digital Mic (DMIC)`; speakers user-confirmed audible, microphone captured speech.

> **Hardware verification scope**: the `2026-10-19` verification above covers the PCM-index fix plus mic/speaker output only. The SSM4567 `BootSequence` `255` -> `191` gain patch (issue #90, added `2026-12-22`) is currently hermetic-test-only and pending on-hardware verification.
