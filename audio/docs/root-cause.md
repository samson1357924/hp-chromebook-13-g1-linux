<!-- markdownlint-disable MD013 -->

# Root Cause: No Speaker Output on Chell AVS (HP Chromebook 13 G1)

## 1. TL;DR

* **Symptom**: No sound at all. Applications "play" their streams and exit 0, but nothing is audible; `wpctl status` lists only `Dummy Output`.
* **Primary chain (verified 2026-10-19, kernel 7.0.0-38)**: the distro UCM references `hw:${CardId},1` (SSM4567/NAU8825 playback) and `hw:${CardId},2` (DMIC capture), but kernel >= 6.16 exposes SSM4567/NAU8825/DMIC as PCM device `0` only; the HDMI card (`avs_hdaudio`) keeps devices `0`-`2` (HDMI1-HDMI3). PipeWire's ACP backend cannot build the HiFi profile, every card keeps profile `off`, no hardware sink/source exists and PipeWire falls back to the silent `Dummy Output` (auto_null).
* **`alsaucm` parsing is not proof**: `alsaucm -c hw:SSM4567 dump text` exits 0 and prints `Verb.HiFi` even while the profile cannot be built - alsa-lib parses the file without opening the referenced PCM.
* **Discriminating checks**: `wpctl status` shows only `Dummy Output`; `pw-dump` card profiles are all `off`; `aplay -D hw:SSM4567,1` fails ENOENT on both fixed and unfixed systems (kernel >= 6.16 exposes only device 0, so it is **not** the discriminator — check `wpctl status` and `grep hw:\\${CardId},` in the UCM); a bare `aplay -D hw:SSM4567,0` returns EBUSY while PipeWire's sink holds the PCM, which is expected.
* **Secondary / historical defects**: HDMI vs speakers priority tie (mitigated by `50-avs-chell.conf`, speakers 1500 > HDMI 500; matters when a display is attached) and missing `conf.d` fallback symlinks (created by the installer).
* **Volume**: after the sink appears, WirePlumber restores its saved node volume (observed 0.06 = 6%) and overrides the installer's `DSP Volume`; the persistent knob is `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5`. A second, opposite volume defect also applies: the distro SSM4567 top-level UCM conf `BootSequence` applies Left/Right Master `255` (+24 dB) on initial card setup / `alsactl init` when saved card state is absent or re-initialized (persisted into `/var/lib/alsa/asound.state`), so the GNOME/WirePlumber first step at 6% (-24 dB at the DSP) gives net gain ≈0 dB (0 dBFS output for full-scale input; first step near full-scale, higher steps clip); the installer patches that `BootSequence` `255` -> `191` (0 dB) persistently.
* **Not firmware**: `/sys/.../avs/fw_version = 9.21.0.4899` with no load errors; Chell uses AVS, never SOF.
* **Fix**: `sudo ./audio/install-audio.sh --install` (conf.d symlinks + `,1`/`,2` -> `,0` PCM indices + SSM4567 BootSequence Master `255` -> `191` + mixers + WirePlumber). **Re-run it after every `alsa-ucm-conf` update** - package upgrades overwrite the patched HiFi files and may revert the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` BootSequence to `255`, reintroducing both defects.

## 2. Affected Environment

* Sound: `avs_ssm4567` (speakers, SSP0), `avs_nau8825` (headset, SSP1), `avs_dmic`, `avs_hdaudio`, `avs_probe` - **Intel AVS** (`snd_soc_avs`), not SOF.
* OS: Ubuntu 26.04.1 LTS, kernel 7.0.0-38-generic, PipeWire 1.6.2, WirePlumber 0.5.13, alsa-ucm-conf 1.2.15.3-1ubuntu1.7 (verified 2026-10-19).
* UCM: Ubuntu ships only the old DMI-named lookup (`conf.d/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf`); the new-style UCM for kernel >= 6.16 is still an open upstream PR (see [upstream.md](upstream.md)).
* Cards and their numbers are non-deterministic - always use ALSA IDs (`hw:SSM4567`, `hw:NAU8825`, `hw:DMIC`, `hw:HDMI`) and device index `0`.
* Status after the fix: sink `Built-in Speakers (SSM4567)` and source `Internal Digital Mic (DMIC)`; speakers user-confirmed audible, microphone verified with `pw-record` capturing speech.

## 3. The Failure Chain Actually Observed (kernel >= 6.16)

1. **UCM references a PCM device that does not exist.** Legacy UCM files ship `PlaybackPCM "hw:${CardId},1"` (SSM4567, NAU8825) and `CapturePCM "hw:${CardId},2"` (DMIC), but kernel >= 6.16 renumbered the front-end PCMs: SSM4567/NAU8825/DMIC expose only `hw:${CardId},0` (the HDMI card keeps devices `0`-`2`).
2. **Parsing still succeeds.** The `conf.d` fallback symlinks are present and `alsaucm -c hw:SSM4567 dump text` exits 0; alsa-lib expands the UCM text without opening the PCM, so this check cannot see the mismatch.
3. **ACP cannot build the HiFi profile.** PipeWire's ALSA Card Profile backend tries to open the UCM-referenced PCM, fails, and leaves the card with only the `{off, pro-audio}` profile set, active profile `off`.
4. **No hardware sink exists.** PipeWire creates its fallback sink `Dummy Output` (auto_null). Applications open the null sink, exit 0, and everything "plays" silently.

### Discriminating Checks

| Check | Failing state (observed) | Working state |
|---|---|---|
| `wpctl status` Sinks: | only `Dummy Output` | `* Built-in Speakers (SSM4567)` |
| `pw-dump` card profiles | only `off` / `pro-audio`, active `off` | `HiFi` offered (and active for SSM4567/DMIC) |
| `aplay -D hw:SSM4567,1 <wav>` | `audio open error: No such file or directory` (ENOENT) | - |
| `aplay -D hw:SSM4567,0 <wav>` | streams fine (no PipeWire sink holds the PCM) | device exists; a bare `aplay` returns `EBUSY` while the PipeWire sink holds the PCM - expected |
| `arecord -D hw:DMIC,2 ...` | ENOENT | - |
| `arecord -D hw:DMIC,0 ...` | captures fine | captures fine |
| `alsaucm -c hw:SSM4567 dump text` | exit 0, `Verb.HiFi` printed - **not sufficient evidence** | exit 0 |

> **Historical note**: on older setups the same silent failure could be caused by missing `conf.d` fallback symlinks; in that case `alsaucm -c hw:SSM4567 dump text` fails with `-2` and detects the problem. The installer still creates those symlinks; both defects must be fixed for the HiFi profile to build.

## 4. Upstream Cause

* **Kernel >= 6.16 renamed the AVS cards and renumbered their PCM devices**:
  * [`1581d5c`](https://github.com/torvalds/linux/commit/1581d5c68208) - "ASoC: Intel: avs: boards: Add Kconfig option for obsolete card names" (module parameter `snd-soc-avs.obsolete_card_names`).
  * [`25293be`](https://github.com/torvalds/linux/commit/25293be4a778) - "ASoC: Intel: avs: Update machine board card names": new names (driver `avs_ssm4567`, long name `AVS I2S SSM4567`, ...) and front-end PCM renumbering - the PCM device number now follows the topology-provided DAI-link `pcm_id` (enabled by `use_dai_pcm_id`; `drv->use_dai_pcm_id = !obsolete_card_names` in `sound/soc/intel/avs/pcm.c`), leaving device `0` only on SSM4567/NAU8825/DMIC (the HDMI card keeps devices `0`-`2`).
* The legacy SKL driver was removed in 6.12 ([`a882f4d`](https://github.com/torvalds/linux/commit/a882f4d750ee); the old `skl_nau88l25_ssm4567` board: [`4dbf2f9`](https://github.com/torvalds/linux/commit/4dbf2f9a725d)) - AVS is the only path on Chell.
* Ubuntu 26.04 still ships the old DMI-named UCM; the new-style UCM is upstream PR [alsa-ucm-conf #571](https://github.com/alsa-project/alsa-ucm-conf/pull/571) (open as of 2026-10).
* The community workaround `obsolete_card_names=1` (+ `dsp_driver=4`) and its trade-offs are documented in [upstream.md](upstream.md).

## 5. Wrong Explanations (excluded)

| Theory | Refutation |
|---|---|
| SOF firmware missing (`sof-cml.ri` / `firmware-sof-signed`) | Chell uses AVS, not SOF; `lsmod` shows `snd_soc_avs*` (SOF only as an HDA shim); `fw_version = 9.21.0.4899` loads with no errors |
| Reinstalling `alsa-ucm-conf` fixes it | The opposite: the package restores the stock `,1`/`,2` indices, overwrites the patched HiFi files and reverts the top-level SSM4567 `Hewlett_Packard-Chell-1.0.conf` BootSequence Master to `255` - re-run the installer after any package update (it force-refreshes the manifest-aware backup baseline before atomically patching `255` -> `191`; uninstall/rollback restores the original distro file, or the refreshed baseline after a re-run; if a newer package ships native `191` — including a byte-identical copy detected via `bootsequence_pkg_id` manifest provenance — re-running `--install` refreshes the baseline so `--uninstall` preserves it instead of restoring an outdated `255` backup; running `--uninstall` without re-running `--install` first still restores the previously recorded baseline) |
| "`Dummy Output` is a SOF single-card issue, not applicable to Chell" | The old `sofrt5682` single-card scenario still does not apply, but on Chell `Dummy Output` (auto_null) is the **symptom** of the failed AVS HiFi profile - see section 3 |
| DMIC NHLT warning `Endpoint format configuration not found` (x6 per DMIC open) | Warning only - capture works after the PCM index fix (verified with `pw-record` capturing speech) |
| HDMI/speakers priority tie | Secondary: handled by `50-avs-chell.conf` (speakers 1500 > HDMI 500); only matters when a display with audio is attached |

## 6. Volume (DSP Volume Re-framed)

* The installer sets the `DSP Volume` mixer, but on login **WirePlumber restores its saved node volume** and writes it to the control, overriding the installer (observed: node volume 0.06 = 6%, `DSP Volume` ended at 128843776, about -24 dB).
* The persistent, user-facing knob is the WirePlumber node volume:

```bash
wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5   # persistent correction
wpctl get-volume @DEFAULT_AUDIO_SINK@       # check; values below 0.2 are suspicious
```

`audio/diagnose-audio.sh` warns when the default sink volume is below 0.2.

A second volume defect has the opposite sign. The distro `alsa-ucm-conf` `BootSequence` in the SSM4567 top-level conf `/usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` (not a `*-HiFi.conf`) sets Left/Right Master Playback Volume to `255` (+24.00 dB) on initial card setup / `alsactl init` when saved card state is absent or re-initialized (which persists into `/var/lib/alsa/asound.state`; `install_audio` itself runs `alsactl init` before `fix_mixers()`), undoing the live `191` (`0.00 dB`, hardware register `0x40`; `255 - 191 = 64` steps × `0.375 dB = 24.00 dB`) that `fix_mixers` sets. Per ALSA UCM documentation, once `/var/lib/alsa/asound.state` exists, `alsactl restore` restores saved values rather than re-running `BootSequence` — unlike `FixedBootSequence` (runs unconditionally on every boot/init, even with saved state), verb `EnableSequence`, or live mixer values — so verify initial init, normal reboot with saved state, and re-login / WirePlumber restart separately. With the WirePlumber/GNOME first step at 6% (-24 dB at the DSP) the net gain is -24 + 24 ≈ 0 dB (0 dBFS output for full-scale input), so one volume step is already near full-scale and higher steps clip. The installer patches `255` -> `191` in that canonical file (never via a `conf.d` symlink) using a strict `python3 -I` top-level `BootSequence` parser (ignores comments, unrelated sections, and decoys; fails closed on targeted `FixedBootSequence`, any `FixedBootSequence` not followed by `[`, ALSA dotted/prefixed/nested/quoted overrides such as `BootSequence.1`/`!BootSequence`/`If.x.True.BootSequence`, nested `{}`/`[]` or `Include`/`If` inside `BootSequence`, prefixed `cset`, and odd-backslash line continuations inside quoted `cset` arguments in top-level `BootSequence`; preserves tabs, CRLF, and non-target bytes; rejects symlinks, non-regular files such as directories/FIFOs, unreadable/empty/binary/malformed files, and aborts fail-closed without modifying the target). It stages and verifies the replacement, checks `dev/ino/size/uid/gid/mode/SHA-256` TOCTOU file fingerprints (including during `ok`+`MISMATCH` baseline refreshes), refreshes the `backup_file_manifest_aware` snapshot (atomically clearing stale `bootsequence_pkg_id` on `force=1`), and atomically replaces the file (`mv -fT` + best-effort directory `fsync`; `mv -fT` does not preserve xattrs, ACLs, or hardlinks). `bootsequence_pkg_id` manifest provenance (`dpkg md5sums`/`rpm -Vf`/`pacman -Qkk` per-file tri-state verification for pre-provenance legacy manifest records lacking `bootsequence_pkg_id`) handles byte-identical native-`191` package upgrades (manual/non-packaged byte-identical copies cannot be distinguished). After an `alsa-ucm-conf` update reverting Master to `255`, re-running `--install` refreshes the baseline before patching; when a newer package ships native `191`, re-running `--install` detects either the byte mismatch or package-version change and refreshes the baseline so `--uninstall` preserves it (running `--uninstall` *without* re-running `--install` first would still restore the previously recorded baseline); when unchanged at the same package version and exact installer-patched copy, re-running `--install` is a no-op keeping the original `255` backup. During install, `fix_mixers()` writes and reads back Left/Right Master `<= 191` before raising `DSP Volume`, enabling Speaker/Boost switches, or calling `alsactl store` (defensively muting switches when `amixer` is present and `info` succeeds; when `amixer` is absent or `info` fails while `/proc/asound/cards` lists SSM4567 or is unreadable, it skips `alsactl store` without muting). If step 1 aborts at the `BootSequence` check, the installer lists already-applied steps (pre-step snapshots [`asound.state`/live mixer snapshot, `wpctl` sidecar], UCM fallback symlinks, PCM index fixes, recorded backups) and points to `--uninstall` (plus reinstalling `alsa-ucm-conf` if the stock file was missing or malformed). Any non-`ok` file state (`255`, symlink, missing, non-regular, unreadable, empty, binary, malformed, or parser error) fails `check_ucm_ssm4567_bootsequence` (rc `1` in `audio/install-audio.sh --check`) and warns in `audio/diagnose-audio.sh` [4/6]; live mixer checks in both `--check` and `diagnose-audio.sh` [5/6] share `ssm4567_live_mixer_report()` and remain warn-only (no rc change; `diagnose-audio.sh` exit stays `0`).

## 7. Fix and Package-Update Caveat

```bash
sudo ./audio/install-audio.sh --install    # conf.d symlinks, ,1/,2 -> ,0 PCM indices, SSM4567 BootSequence 255 -> 191, mixers, WirePlumber
./audio/diagnose-audio.sh                  # 6-dimension verification
wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5  # if the restored node volume is too low
speaker-test -D plughw:SSM4567,0 -c2 -l1   # pink noise on both speakers
```

Verified after the fix (2026-10-19): `wpctl status` shows sink `* Built-in Speakers (SSM4567)` and source `* Internal Digital Mic (DMIC)`; speakers audible (user-confirmed); microphone captured speech via `pw-record`.

> **Hardware verification scope**: the `2026-10-19` verification above covers the PCM-index fix plus mic/speaker output only. The SSM4567 `BootSequence` `255` -> `191` gain patch (issue #90, added `2026-12-22`, hardened in PR #91) is covered by hermetic tests; partial on-hardware checks (`alsactl init 3` [card index `3` is session-specific] and `--check`/`diagnose-audio.sh`) are tracked in PR #91 while full cold-reboot, normal reboot with saved state, re-login / WirePlumber restart, `obsolete_card_names=1` (`-cSSM4567` card ID and gain patch), and listening verification remain pending.

> **Package updates reintroduce the failure.** Upgrading `alsa-ucm-conf` overwrites `Intel/avs/**-HiFi.conf`, restoring the stale `,1`/`,2` PCM indices, and may revert the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` BootSequence Master from `191` back to `255` (+24 dB), making the first volume step near full-scale again. Re-run `sudo ./audio/install-audio.sh --install` after such updates to re-patch both. This is very likely how this machine regressed before this session.

## 8. Pitfalls

* **PCM index**: on kernel >= 6.16, SSM4567/NAU8825/DMIC expose PCM device `0` only (the HDMI card keeps `0`-`2`); the old `,1` (SSM4567/NAU8825) and `,2` (DMIC) templates open nothing - `ENOENT` even when `alsaucm` parses fine.
* **`alsaucm` is not enough**: `alsaucm -c hw:SSM4567 dump text` must show `Verb.HiFi` **and** the referenced PCM must exist; check `aplay -l` / `arecord -l` for device `0`.
* **plughw vs hw**: `hw:SSM4567,0` only accepts 2ch; `aplay -D hw:SSM4567,0 Front_Center.wav` (mono) fails `Channels count non available` - use `plughw:SSM4567,0` or `speaker-test -c2`.
* **Card numbers are dynamic**: use ALSA IDs, never fixed numbers.
* **Per-user WirePlumber shadowing**: `~/.config/wireplumber/wireplumber.conf.d/50-avs-rules.conf` shadows `/etc`; the install script removes legacy copies.
* **DMIC NHLT warning**: `Endpoint format configuration not found` (repeated per DMIC open) is harmless; capture works.
* **SSM4567 BootSequence gain (too loud, opposite sign)**: the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` `BootSequence` sets Left/Right Master to `255` (+24 dB) on initial card setup / `alsactl init` when saved state is absent or re-initialized (persisted into `/var/lib/alsa/asound.state`; once saved, `alsactl restore` restores saved values rather than re-running `BootSequence`), overriding the live `191`; GNOME's 6% first step (-24 dB at the DSP) then gives net gain ≈0 dB (0 dBFS output for full-scale input), so the first step is near full-scale and higher steps clip. Check with `amixer -cSSM4567 cget name='Left Master Playback Volume'` (and Right) plus a grep of the top-level conf; `--check` and `diagnose-audio.sh` warn on `255` (and other abnormal file/mixer states). An `alsa-ucm-conf` update may revert the file to `255` - re-run the installer to restore `191`.

## 9. Fallback Routing Limits (no UCM / no priority fix)

Example enumeration (card numbers change between boots):

| Example card | PCM | Role |
|---|---|---|
| 0 | hw:NAU8825,0 | Headphone playback + headset capture (JackControl) |
| 2 | hw:HDMI,0/1/2 | HDMI playback |
| 3 | hw:DMIC,0 | DMIC capture 2ch |
| 4 | hw:SSM4567,0 | Speaker playback |

Without the UCM PCM fix there is no HiFi profile at all (silent `Dummy Output`); without the priority rules HDMI can take over the default sink when a display is attached; without UCM there is no `JackControl` binding for headphone auto-switch (auto-switch not fully evidenced).

See [upstream.md](upstream.md) for AVS upstream tracking and the `obsolete_card_names` alternative.
