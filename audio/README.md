<!-- markdownlint-disable-file -->


# 🔊 Audio - HP Chromebook 13 G1 (CHELL, AVS)

Chell uses **Intel AVS** (`snd_soc_avs`) instead of SOF. Independent multi-card architecture (card numbers are dynamic — use ALSA IDs, not fixed numbers):

| Example Card | ALSA ID | Codec/Function | Device (example) | PCM | PipeWire Role |
|------|---------|---------------|--------|-----|--------------|
| 0 | `avs_dmic` | DMIC digital mic array | `hw:DMIC,0` (`hw:0,0` example) | capture 2ch | Source `Internal Mic` |
| 1 | `avs_probe` | Compress-Offload probe | — | compress | — |
| 2 | `avs_hdaudio` | Intel Skylake HDMI | `hw:HDMI,0/1/2` (`hw:2,0/1/2` example) | playback 3× HDMI | Sink `HDMI` |
| 3 | `avs_nau8825` | Nuvoton NAU8825 Headphone/Headset Mic | `hw:NAU8825,0` (`hw:3,0` example) | playback+capture | Sink `Headphones` / Source `Headset Mic` |
| 4 | `avs_ssm4567` | ADI SSM4567 Stereo Speakers | `hw:SSM4567,0` (`hw:4,0` example) | playback 2ch | Sink `Speakers` |

> **Card enumeration is non-deterministic** — the card numbers change between boots (e.g. one boot may show `0=HDMI 1=DMIC 2=SSM4567 4=NAU8825`). Always use `hw:SSM4567`/`hw:NAU8825`/`hw:DMIC`/`hw:HDMI`, or look up the current IDs with `cat /proc/asound/cards`, instead of hard-coded `hw:4,0`. Example: `alsaucm -c hw:SSM4567 dump text` / `amixer -c SSM4567 cget 'DSP Volume'`.

> **PCM Index**: On kernel >= 6.16, SSM4567/NAU8825/DMIC expose PCM device `0` only; the HDMI card (`avs_hdaudio`) keeps devices `0`-`2` (HDMI1-HDMI3). The legacy `PlaybackPCM "hw:${CardId},1"` (SSM4567/NAU8825) and `CapturePCM "hw:${CardId},2"` (DMIC) templates are wrong and make the PipeWire ACP HiFi profile fail - symptom: only `Dummy Output`, everything plays silently. The installer rewrites both indices to `hw:${CardId},0`.

> **SSM4567 BootSequence gain**: the distro top-level UCM conf `/usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` (not a `*-HiFi.conf`) sets Left/Right Master Playback Volume to `255` (+24 dB) in its `BootSequence`, which per ALSA UCM documentation runs on initial card setup / `alsactl init` when saved card state is absent or re-initialized (persisted into `/var/lib/alsa/asound.state`; once saved, `alsactl restore` restores saved values rather than re-running `BootSequence`; note `install_audio()` itself runs card-scoped `alsactl init <card>` before `fix_mixers()`), undoing the live `191` (`0 dB`) that `fix_mixers()` sets. With GNOME's first step at 6% (-24 dB at the DSP) the net gain is ≈0 dB (0 dBFS output for full-scale input), so the first step is near full-scale and higher steps clip. The installer patches `255` -> `191` in that canonical file (never via a `conf.d` symlink; rejects ALSA native `<...>` include directives outside `#` comments and quoted strings while top-level `Include` blocks remain out of scope; rejects symlinks, non-regular, unreadable, empty, binary, malformed files, and ALSA dotted/prefixed/nested overrides such as `BootSequence.1`/`!BootSequence`/`If.x.True.BootSequence`, any `FixedBootSequence` not followed by `[`, nested `{}`/`[]`, `Include`/`If` inside `BootSequence`, prefixed `cset`, and odd-backslash line continuations inside quoted `cset` arguments in top-level `BootSequence`; uses `python3 -I` scoped top-level parsing and atomic staging with `mv -fT` [does not preserve xattrs/ACLs/hardlinks] + best-effort directory `fsync` + `dev/ino/size/uid/gid/mode/SHA-256` TOCTOU fingerprint checks incl. `expected_fp` around shipped-content checks), backed up with `backup_file_manifest_aware` and `bootsequence_pkg_id` provenance (`ssm4567_bootsequence_pkg_matches_shipped`: `dpkg md5sums`/`rpm -Vf`/`pacman -Qkk` per-file tri-state shipped-content check for both pre-provenance legacy manifest records lacking `bootsequence_pkg_id` and `rec_pkg != cur_pkg` transitions; atomic clear on `force=1`). Scripts resolve AVS card IDs by exact driver name (`avs_ssm4567`, etc.) rather than hardcoding `-cSSM4567`. `install_audio()` runs card-scoped `alsactl init <card>` and gates steps 4–5 (PipeWire/WirePlumber restart, default-sink pin, post-restart Master re-verify, and completion banner) on verified safety; `fix_mixers()` pre-mutes and verifies all 4 Speaker/Boost switches `off` before setting/verifying Master `<= 191`, strictly verifies `DSP Volume` readback, re-enables switches, runs card-scoped `alsactl store <card>` for SSM4567 only when re-enable succeeds (NAU8825/DMIC store independently), and sets `FIX_MIXERS_SSM_SAFE=1` only after `alsactl store <card>` succeeds or card absence is confirmed. After an `alsa-ucm-conf` upgrade reverting Master to `255`, re-running `--install` refreshes the backup baseline before patching; when a newer package ships verified native `191` (including byte-identical copies detected via `bootsequence_pkg_id`), re-running `--install` refreshes the baseline so `--uninstall` preserves it instead of restoring an outdated `255` backup (`rec_pkg != cur_pkg` mismatches, indeterminate shipped-content checks on tracked or pre-provenance records, and unowned/indeterminate ownership keep the existing backup baseline and warn not to run `--uninstall` directly, whereas pre-provenance `cur_pkg_rc=0` + `ship_rc=1` silently stamps `bootsequence_pkg_id = cur_pkg`; manual/non-packaged byte-identical copies cannot be distinguished; running `--uninstall` *without* re-running `--install` first still restores the previously recorded baseline); when unchanged at the same package version and exact installer-patched copy, re-running is a no-op keeping the original `255` backup.

## Architecture Diagram

```text
                        ┌─ avs_dmic (DMIC-2ch) ──► Mic Source
                        ├─ avs_ssm4567 ─────────► Speaker Sink  (priority 1500)
PipeWire / WirePlumber ─┤
                        ├─ avs_nau8825 ─────────► Headphone Sink (priority 2000, JackControl)
                        │                      └─ Headset Mic Source
                        └─ avs_hdaudio ───────► HDMI Sinks (priority 500, lower than internal speakers)
```

## Quick Troubleshooting

| Symptom | Cause | Solution |
|------|------|------|
| `wpctl status` shows only `Dummy Output`; apps "play" silently (exit 0) | UCM references `hw:${CardId},1`/`,2` but kernel >= 6.16 exposes those cards as PCM device `0` only; the ACP HiFi profile cannot build and cards stay on profile `off` | `sudo ./audio/install-audio.sh --install` (patches the PCM indices), then restart PipeWire/re-login. `alsaucm ... dump text` may still exit 0 - it is not proof the profile works |
| `alsaucm -c hw:SSM4567 dump text` reports `-2` | `conf.d/avs_ssm4567/AVS I2S SSM4567.conf` missing | Run `./audio/install-audio.sh` to create fallback symlinks |
| Sink appears but playback is near-silent | WirePlumber restored a low saved node volume (observed 0.06 = 6%) and overrode the DSP mixer | `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5`; check with `wpctl get-volume @DEFAULT_AUDIO_SINK@` |
| `amixer -c SSM4567` DSP Volume = 0 | Digital volume muted | Re-run the install script; never use small values (range `0..2147483647`, `80` is still mute) |
| No microphone / `Internal Digital Mic (DMIC)` missing | Same PCM index bug for DMIC (`CapturePCM "hw:${CardId},2"`) | Re-run `sudo ./audio/install-audio.sh --install` (rewrites `,2` -> `,0`); verify with `pw-record` |
| Speakers suddenly far too loud; first volume step near full-scale | SSM4567 BootSequence Left/Right Master = `255` (+24 dB) in the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` (GNOME first step 6% = -24 dB at the DSP, net gain ≈0 dB / 0 dBFS output for full-scale input, higher steps clip) | Check `amixer -cSSM4567 cget name='Left Master Playback Volume'` (and Right) for `255`; re-run `sudo ./audio/install-audio.sh --install` (patches BootSequence `255` -> `191`) |
| Sound breaks or turns far too loud after `apt upgrade` | An `alsa-ucm-conf` update overwrote the patched `Intel/avs/**-HiFi.conf` files and/or reverted the top-level `Hewlett_Packard-Chell-1.0.conf` BootSequence Master to `255` | Re-run `sudo ./audio/install-audio.sh --install` |
| Default sink is HDMI (e.g. display attached) | HDMI and speakers both at `priority 1000` without the WirePlumber rule | Deploy `50-avs-chell.conf` (speakers 1500 > HDMI 500) and `wpctl set-default` |
| Headphone insertion does not auto-switch | NAU8825 JackControl below threshold or priority not raised | Check `amixer -c NAU8825` JackControl, verify WirePlumber priority 2000 (auto-switch not fully evidenced) |

## Quick Start

```bash
# Diagnosis
./audio/diagnose-audio.sh
./audio/diagnose-audio.sh -o /tmp/audio-report.txt

# Fix (UCM fallback + PCM fix + SSM4567 BootSequence 255 -> 191 + mixer unmute + WirePlumber priority + anti-pop)
sudo ./audio/install-audio.sh --install
sudo ./audio/install-audio.sh --check      # check only
sudo ./audio/install-audio.sh --uninstall  # rollback

# Verification (use ALSA IDs — card numbers are dynamic)
speaker-test -D plughw:SSM4567,0 -c2 -l1          # Speakers (stereo, must use plughw to avoid mono trap)
speaker-test -D plughw:NAU8825,0 -c2 -l1          # Headphones
arecord -D plughw:DMIC,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav && pw-play /tmp/mic.wav
wpctl status                                      # Confirm speaker sink + HiFi profile
alsaucm -c hw:SSM4567 dump text | head -n 40      # Confirm Verb.HiFi OK (necessary, not sufficient)
```

> **After every `alsa-ucm-conf` update**, re-run `sudo ./audio/install-audio.sh --install`: package upgrades overwrite the patched `Intel/avs/**-HiFi.conf` files (the "Dummy Output" failure returns) and may revert the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` BootSequence Master from `191` back to `255` (+24 dB, first step near full-scale). `./audio/install-audio.sh --check` and `./audio/diagnose-audio.sh` warn explicitly on a BootSequence/live `255`.

## Scripts & Configuration

| File | Purpose |
|------|------|
| `audio/install-audio.sh` | Main install script: UCM fallback, PCM index `,1`/`,2` -> `,0` fix, SSM4567 BootSequence Master `255` -> `191` in the top-level `Hewlett_Packard-Chell-1.0.conf`, mixer, WirePlumber |
| `audio/diagnose-audio.sh` | 6-dimension AVS diagnostics (DMI/Module/Firmware/ALSA/Mixer/PipeWire) incl. PCM-index, Dummy-Output and BootSequence/live Master `255` checks |
| `audio/wireplumber/50-avs-chell.conf` | WirePlumber priority rules (Speakers 1500 > HDMI 500, Headphones 2000) |
| `power/wireplumber/50-disable-suspend.conf` | Prevent idle suspend pops (session.suspend-timeout-seconds=0) |
| `audio/ucm/README.md` | AVS does not need sof-rt5682 mirror, only distro UCM patch notes |

## Documentation

- Deep dive root cause: `audio/docs/root-cause.md`
- Diagnostics SOP: `audio/docs/diagnostics.md`
- Upstream tracking: `audio/docs/upstream.md`

## Pitfalls

- **alsa-lib search path**: only searches `conf.d/${Driver}/${CardLongName}.conf` and `conf.d/${Driver}/${Driver}.conf`; the distro only ships the old DMI file name, so the installer creates `AVS I2S SSM4567.conf` (new long name) and `avs_ssm4567.conf` (driver) fallbacks.
- **PCM index trap**: kernel >= 6.16 exposes SSM4567/NAU8825/DMIC as `hw:${CardId},0` only (the HDMI card keeps `0`-`2`); legacy `,1`/`,2` templates make the ACP HiFi profile fail. `alsaucm` parsing OK (exit 0, `Verb.HiFi`) does NOT prove the profile works.
- **`alsa-ucm-conf` update trap**: package upgrades overwrite the patched `Intel/avs/**-HiFi.conf` (the "Dummy Output" failure returns) and may revert the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` BootSequence Master to `255` (+24 dB; first volume step near full-scale); re-run `sudo ./audio/install-audio.sh --install` to re-patch both.
- **stereo-fallback / Dummy Output trap**: when the HiFi profile fails to build, PipeWire falls back to the silent `Dummy Output` (auto_null); the older stereo-fallback mode instead exposed all sinks at priority 1000 so HDMI could preempt.
- **plughw vs hw**: AVS SSM4567 `hw:SSM4567,0` only accepts 2ch S24_LE, `aplay -D hw:SSM4567,0 Front_Center.wav` (mono) will report `Channels count non available`, use `plughw:SSM4567,0` or `speaker-test -c2`.
