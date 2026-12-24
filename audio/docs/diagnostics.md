<!-- markdownlint-disable MD013 -->

# Audio Diagnostics SOP (Chell AVS)

## 1. Prerequisites

* `alsa-utils`, `pipewire`, `wireplumber`, `pipewire-tools`
* Run from a normal login session (not via `sudo -i` without `XDG_RUNTIME_DIR`)
* Since 2026-10, `./audio/diagnose-audio.sh` automates the key checks: stale UCM PCM index (`hw:${CardId},1`/`,2` vs `,0`, boundary-safe), missing speaker sink (`Dummy Output`), low default-sink volume, and the SSM4567 BootSequence/live Master `255` gain ([4/6] file signal, [5/6] live signal). It degrades gracefully (exit 0) when tools or a session are unavailable.

## 2. Toolchain

### 2.1 `wpctl status`

Sinks/sources, `*` default marker. Focus on the **Sinks section**: a working system shows `* Built-in Speakers (SSM4567)`; the kernel >= 6.16 UCM failure shows only `Dummy Output` (auto_null).

```bash
wpctl status | sed -n '/Sinks:/,/Sources:/p'
```

### 2.2 `pw-dump` + priority and profiles

```bash
pw-dump | python3 -c "
import json,sys
data=json.load(sys.stdin)
for n in data:
  if n.get('type')=='PipeWire:Interface:Node':
    props=n.get('info',{}).get('props',{})
    if 'media.class' in props:
        print(props.get('node.name'), props.get('priority.session'), props.get('node.description'))
"
# Expect: avs_ssm4567 1500 Built-in Speakers (SSM4567)
#         avs_dmic 1500 Internal Digital Mic
```

Card profiles - the failure signature is a missing `HiFi` profile. With a stale UCM PCM index the ACP profile build fails and every AVS card offers only `{off, pro-audio}` with active profile `off`:

```bash
pw-dump | python3 -c "
import json,sys
for d in json.load(sys.stdin):
    if d.get('type') == 'PipeWire:Interface:Device':
        p = d.get('info', {}).get('props', {})
        if p.get('device.api') == 'alsa':
            params = d.get('info', {}).get('params', {})
            offered = ','.join(x.get('name', '?') for x in params.get('EnumProfile', []))
            active = ','.join(x.get('name', '?') for x in params.get('Profile', [])) or '(none)'
            print(p.get('device.name'), '| offered:', offered, '| active:', active)
"
# Working:   ...avs_ssm4567... | offered: off,HiFi,pro-audio | active: HiFi
# Failure:   ...avs_ssm4567... | offered: off,pro-audio | active: off
# Note: idle cards may legitimately stay on "off" (HDMI without a display, NAU8825 without headphones);
#       the SSM4567 (speakers) and DMIC entries are the decisive ones.
```

### 2.3 `alsaucm dump` + PCM device existence

```bash
alsaucm -c hw:SSM4567 dump text | head -n 40  # Speakers
alsaucm -c hw:NAU8825 dump text | head -n 40  # Headphones
alsaucm -c hw:DMIC dump text | head -n 40     # DMIC
# Expect: Verb.HiFi with hw:${CardId},0 in PlaybackPCM / CapturePCM
```

**Caveat**: exit 0 and `Verb.HiFi` are necessary but **not sufficient**. alsa-lib only parses the UCM text; the referenced PCM may still not exist and the ACP profile build then fails. Always cross-check the device:

```bash
aplay -l | grep -A2 SSM4567        # kernel >= 6.16: only "device 0"
aplay -D hw:SSM4567,1 /usr/share/sounds/alsa/Front_Left.wav 2>&1 | tail -n2
# Failing state: "audio open error: No such file or directory" (ENOENT)
arecord -D hw:DMIC,2 -d1 /dev/null 2>&1 | tail -n2   # ENOENT on current kernels
# Stale PCM index in the UCM files (boundary-safe pattern used by diagnose-audio.sh):
grep -RE 'hw:\$\{CardId\},[12]([^0-9]|$)' /usr/share/alsa/ucm2/Intel/avs/avs_{ssm4567,nau8825,dmic}/*-HiFi.conf
# No output = OK; matches are the stale indices that break the ACP profile build.
# SSM4567 BootSequence gain lives in the TOP-LEVEL conf, not a *-HiFi.conf file,
# so a *-HiFi.conf-only grep misses it; expect 191 (255 = +24 dB, first step near full-scale):
grep -E "(Left|Right) Master Playback Volume" /usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf
```

### 2.4 `amixer` + WirePlumber volume

```bash
amixer -cSSM4567 cget name='DSP Volume'   # installer sets ~1500000000; range 0..2147483647 (small values like 80 are still mute)
amixer -cSSM4567 cget name='Left Master Playback Volume'   # expect 191 (0 dB); 255 = +24 dB BootSequence gain, first step near full-scale
amixer -cSSM4567 cget name='Right Master Playback Volume'  # expect 191 (0 dB); live warnings from ssm4567_live_mixer_report() are warn-only in --check and diagnose-audio.sh [5/6] (no rc change; diagnose exit stays 0)
wpctl get-volume @DEFAULT_AUDIO_SINK@     # WirePlumber node volume; below 0.2 is suspicious
wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5 # persistent correction
amixer -cNAU8825 cget iface=CARD,name='Headphone Jack'   # jack detection
```

Note: on login WirePlumber restores its saved node volume and writes it to `DSP Volume`, overriding the installer's mixer value (observed 0.06 = 6%, mixer about -24 dB). Separately, per ALSA UCM documentation, the SSM4567 `BootSequence` in the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` applies Left/Right Master `255` (+24 dB) on initial card setup / `alsactl init` when saved card state is absent or re-initialized (which persists into `/var/lib/alsa/asound.state`; `install_audio` itself runs card-scoped `alsactl init <card>` before `fix_mixers()`). Once `asound.state` exists, `alsactl restore` restores saved values instead of re-running `BootSequence` — distinct from `FixedBootSequence` (runs unconditionally on every boot/init, even with saved state), verb `EnableSequence`, and live mixer values. With the 6% first step (-24 dB at the DSP) the net gain is ≈0 dB (0 dBFS output for full-scale input), so the first step is near full-scale and higher steps clip. The installer patches the `BootSequence` `255` -> `191` (`0 dB`, same value `fix_mixers` sets live) using a strict `python3 -I` top-level `BootSequence` parser (ignores comments, unrelated sections, and decoys; rejects ALSA native `<...>` include directives everywhere outside `#` comments and quoted strings, while top-level `Include` directive blocks remain out of scope; fails closed on targeted `FixedBootSequence`, any `FixedBootSequence` not followed by `[`, nested/quoted/dotted/prefixed `BootSequence` or `FixedBootSequence` overrides such as `BootSequence.1`/`!BootSequence`/`If.x.True.BootSequence`, nested `{}`/`[]` or `Include`/`If` inside `BootSequence`, prefixed `cset`, and odd-backslash line continuations inside quoted `cset` arguments in top-level `BootSequence`; preserves tabs, CRLF, and non-target bytes). Card selection resolves each AVS card by exact driver name (`avs_ssm4567`, `avs_nau8825`, `avs_dmic`, `avs_hdaudio`) from `/proc/asound/cards` (cross-checked with `/sys/class/sound` when available) instead of hardcoding `-cSSM4567`; when the resolved card ID differs from `SSM4567` (e.g. under `obsolete_card_names=1`), messages label it `SSM4567 ($card_id)`. During install, `alsactl init <card>` and `alsactl store <card>` are card-scoped; `fix_mixers()` pre-mutes and reads back all 4 Speaker/Boost switches `off` first, then writes and reads back Left/Right Master `<= 191`, verifies non-zero canonical `DSP Volume` readback (with a `2147483647` fallback + re-readback if muted), re-enables switches (re-muting and verifying on failure), and runs `alsactl store <card>` only when every SSM4567 step succeeds (NAU8825/DMIC store independently). Unverified mute/DSP/store failures or `alsactl init <ssm>` failure skip the PipeWire/WirePlumber restart and default-sink pin; restart failure skips the pin; and if post-restart Master re-verification finds `> 191` (or fails to read back), it runs *after* restart, skips the default-sink pin, and triggers step-5 failure (`partial=1`, `rc=1`, no completion banner). In all those failure cases `install-audio.sh` returns `rc=1` (withholding `speaker-test`/`pw-play` and the completion banner), whereas `--check` and `diagnose-audio.sh [5/6]` keep live mixer findings warn-only (no `rc` change; `diagnose-audio.sh` exits `0`). Verify initial init, normal reboot with saved state, and re-login / WirePlumber restart separately.

### 2.5 `aplay` / `speaker-test`

```bash
speaker-test -D plughw:SSM4567,0 -c2 -l1        # speakers (must be plughw + -c2)
speaker-test -D plughw:NAU8825,0 -c2 -l1        # headphones
arecord -D plughw:DMIC,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav && aplay -D plughw:SSM4567,0 /tmp/mic.wav
```

On kernel >= 6.16, `hw:SSM4567,1` / `hw:DMIC,2` do not exist — an ENOENT here happens on both fixed and unfixed systems (kernel >= 6.16 exposes only device 0), so it is **not** the discriminator; use `wpctl status` and `grep hw:\\${CardId},` in the UCM instead. Mono WAVs via `hw` also fail (`Channels count non available`); use `plughw` or `-c2`.

### 2.6 `dmesg` (AVS)

```bash
sudo dmesg | grep -i -E "avs|ssm4567|nau8825"
```

`Endpoint format configuration not found` (DMIC NHLT, repeated per DMIC open) is a warning only - capture works after the PCM index fix.

## 3. Checklist (failure signatures)

* [ ] `wpctl status` Sinks: only `Dummy Output` (no `Built-in Speakers (SSM4567)`)
* [ ] `pw-dump` AVS cards offer no `HiFi` profile (only `{off, pro-audio}`, active `off`)
* [ ] UCM HiFi files contain a stale `hw:${CardId},1` or `,2` index (automated by `diagnose-audio.sh`)
* [ ] `aplay -D hw:SSM4567,1 ...` fails ENOENT on both fixed and unfixed systems (not the discriminator); `wpctl status` shows only `Dummy Output`; `pw-dump` cards all `off`
* [ ] `alsaucm -c hw:SSM4567 dump text` reports `-2` (missing `conf.d` fallbacks - older failure mode; parsing can also succeed while the profile still fails)
* [ ] `amixer -cSSM4567 cget name='DSP Volume'` shows `values=0`, or `wpctl get-volume @DEFAULT_AUDIO_SINK@` is below 0.2
* [ ] SSM4567 Left/Right Master = `255` (too loud: first step near full-scale) — checked as two separate signals:
  * **File signal** (`SSM4567 BootSequence:` in `audio/install-audio.sh --check` via `check_ucm_ssm4567_bootsequence`, rc `1` on any non-`ok` status; warned by `audio/diagnose-audio.sh` [4/6]): parsed strictly by `python3 -I` on the top-level `BootSequence` of `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` (ignores comments, unrelated sections, and decoys; rejects ALSA native `<...>` include directives everywhere outside `#` comments and quoted strings, while top-level `Include` directive blocks remain out of scope; fails closed on targeted `FixedBootSequence`, any `FixedBootSequence` not followed by `[`, dotted/prefixed/nested/quoted `BootSequence` or `FixedBootSequence` overrides, nested `{}`/`[]` or `Include`/`If` inside `BootSequence`, prefixed `cset`, and odd-backslash line continuations inside quoted `cset` arguments in top-level `BootSequence`; preserves tabs, CRLF, and non-target bytes). Remediation by state (matching `ssm4567_bootsequence_message()`):
    * Stale `255` -> re-run `sudo ./audio/install-audio.sh --install` to patch to `191` (with atomic staging, `uid/gid/mode`+content TOCTOU fingerprint checks, best-effort directory `fsync`, and manifest-aware backup with `bootsequence_pkg_id` provenance; `mv -fT` does not preserve xattrs, ACLs, or hardlinks).
    * `missing` / `empty` -> reinstall `alsa-ucm-conf` (e.g. `sudo apt install --reinstall alsa-ucm-conf`), then re-run `sudo ./audio/install-audio.sh --install`.
    * `unreadable` -> check permissions or reinstall `alsa-ucm-conf`, then re-run `sudo ./audio/install-audio.sh --install`.
    * `symlink` / `non_regular` / `binary` / `malformed` -> inspect or reinstall `alsa-ucm-conf`, then re-run `sudo ./audio/install-audio.sh --install`.
    * In all non-`stale` cases above, the installer fails closed without modifying the file; if step 1 aborts, it lists already-applied steps and points to `--uninstall` before reinstalling/retrying.
    * Parser error (e.g. `python3` unavailable) -> ensure `python3` is installed and inspect the file before re-running `--install`.
  * **Live mixer signal** (shared `ssm4567_live_mixer_report()` in both `--check` under `ALSA Mixers (...)` and `diagnose-audio.sh` [5/6]; resolves card ID by exact `avs_ssm4567` driver name rather than hardcoding `-cSSM4567`, formatting non-`SSM4567` IDs such as under `obsolete_card_names=1` as `SSM4567 ($card_id)`; warn-only in `--check` and `diagnose-audio.sh`, which exits `0`): catches `255`, `> 191`, control-missing/read-failed, unexpected/multi-channel/unparseable formats, and `DSP Volume` muted (including any `0` element in multi-channel values), missing/read-failed, or malformed (all-non-zero multi-channel `DSP Volume` is accepted as `ok`); `0` Master is logged as `info`; `amixer` unavailable, card absent, card table unreadable, ambiguous/inconsistent card identity, or `amixer info` failure while the card is present each warn distinctly. During install, `install_audio()` runs card-scoped `alsactl init <card>`; `fix_mixers()` pre-mutes and reads back all 4 Speaker/Boost switches `off` before setting/verifying Left/Right Master `<= 191`, strictly verifies `DSP Volume` readback (with `2147483647` fallback + re-readback), re-enables switches (re-muting and verifying on failure), and runs card-scoped `alsactl store <card>` only on full SSM4567 success (setting `FIX_MIXERS_SSM_SAFE=1` only after `alsactl store <card>` succeeds or card absence is confirmed; NAU8825/DMIC store independently). `install_audio()` step 4 gates restart and default-sink pin on verified safety (post-restart Master re-verification runs *after* restart, skipping the pin and triggering `partial=1` if `> 191` or unreadable), and step 5 always runs live Master readback (even when `partial != 0`, whenever `SSM4567` resolves and `amixer` is available): any safety or readback failure returns `rc=1`, omits the completion banner, and withholds `speaker-test`/`pw-play`. When `aplay -l` lacks the resolved card (`ssm_aplay_found=0`) but all safety checks pass, `partial` stays `0` and `playback_safe` stays `1`, so install still returns `rc=0` and prints the completion banner while omitting only `speaker-test` (still mentioning `pw-play`). Confirmed card absence with no other failures (`partial=0`) returns `rc=0` without the completion banner and skips the playback recommendation.
* [ ] `/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf` missing
* [ ] UCM `conf.d` fallback symlinks missing (`ls /usr/share/alsa/ucm2/conf.d/avs_ssm4567/`)

## 4. Test Matrix (UCM state × profile × sink)

| Scenario | wpctl Sinks | UCM verb | Playback |
|---|---|---|---|
| Stale PCM index (kernel >= 6.16; e.g. after an `alsa-ucm-conf` update overwrote the patches) | only `Dummy Output` | `alsaucm` parses OK | silent everywhere, exit 0 |
| Missing `conf.d` fallbacks (stock, older failure) | `* HDMI` (priority tie) | `alsaucm` fails `-2` | HDMI silent, speakers silent |
| Fixed, no headphone | `* Built-in Speakers (SSM4567)` (1500) | HiFi | speakers ok (set node volume if restored low) |
| Fixed, headphone in | `* Headphones (NAU8825)` (2000) | HiFi | headphones expected (auto-switch not fully re-verified) |

Note: `speaker-test -D hw:SSM4567,0` needs `-c2`; mono WAV via `hw` fails, use `plughw`.

## 5. Quick Fix

1. `sudo ./audio/install-audio.sh --install`
2. `sudo alsactl store <card>` (done per card by the installer)
3. `systemctl --user restart wireplumber pipewire` (done by the installer)
4. `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5` if the restored node volume is too low
5. Re-run `./audio/diagnose-audio.sh` and check `wpctl status` Sinks:
6. After any `alsa-ucm-conf` package update, run `bash ./audio/install-audio.sh --check` first, then repeat step 1 (updates overwrite the patched HiFi files and may revert the top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` BootSequence Master to `255` - re-running re-patches it to `191`; under `legacy` numbering with UCM already `,0`, the installer aborts at the PCM step by design, so restore stock UCM or disable `obsolete_card_names` first)

## 6. Reporting

```bash
./audio/diagnose-audio.sh -o /tmp/audio-report.txt
cat /tmp/audio-report.txt   # attach to issue
./scripts/sysreport.sh      # full bundle
```

Review any report or bundle for personal data before sharing it: redaction
reduces common identifiers but is not a guarantee of anonymity.
Bundle contents have changed accordingly: `audio/pw-dump.txt` now holds
line-delimited `node.name` fragments (not JSON; use a live `pw-dump` for
device profiles/`EnumProfile`), and `audio/wpctl.txt` is minimized to
Audio Sinks/Sources: retained devices are emitted as canonical labels
derived from matched Chell/system phrases or chip tokens; free-text
personal descriptions are not shipped, and unknown device names are shown
as `<DEVICE>`. If the bundle was run with `sudo`, it is
root-owned with mode `0600` — prefer running without `sudo`, or from your
normal login shell run
`sudo chown "${USER:-$(id -un)}" "<exact-bundle-path>"` (substituting the
exact path printed by `sysreport.sh`, not a wildcard) or copy it via
`sudo install -o "$(id -un)" -m 0600 -- "<exact-bundle-path>" "$HOME/Downloads/"`
before attaching it from a non-root browser.
