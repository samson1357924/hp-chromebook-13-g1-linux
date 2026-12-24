<!-- markdownlint-disable MD013 -->

# Contributing to HP Chromebook 13 G1 Linux Guide

Thank you for your interest in improving hardware support for the HP Chromebook 13 G1 and related ChromeOS devices!

---

## 🛠️ Development & Testing

* **Shell scripts**: run the same ShellCheck invocation as CI (`.github/workflows/lint-and-validate.yml`) — this is the quiet gate (`-S warning` filters style/info findings; `.shellcheckrc` has no severity filter, as ShellCheck 0.11 ignores `severity=` in rc files):

  ```bash
  find . -type f -name "*.sh" -not -path "*/.*/*" -print0 | xargs -0 shellcheck -S warning -x -P lib:scripts:audio:keyboard:power:ec -s bash
  ```

  A plain `shellcheck <file>` instead also reports style/info findings (rc enables all optional checks and follows sources). Plain `shellcheck <file>` runs and editor integrations likewise assume the repository root as the working directory (`.shellcheckrc` `source-path` entries are cwd-relative; the rc uses one `source-path=` directive per directory, unlike the colon-separated CLI `-P` list above, which is correct as shown). For a full audit including style/info and the optional errexit-masking checks (SC2310/SC2311/SC2312), bypass the rc:

  ```bash
  find . -type f -name "*.sh" -not -path "*/.*/*" -print0 | xargs -0 shellcheck --norc -S style --enable=all -x -P lib:scripts:audio:keyboard:power:ec -s bash
  ```

### 1. Fingerprint Driver (`crfpmoc`) — *Not applicable to Chell*

> **Chell (HP Chromebook 13 G1) has no fingerprint hardware.** This section is retained for legacy `c640` compatibility only.

* **Unit Tests**: Compile and run the standalone unit tests:

  ```bash
  cd fingerprint/tests
  gcc -Wall -Wextra -O2 test-crfpmoc-unit.c $(pkg-config --cflags --libs glib-2.0) -o test-crfpmoc-unit
  ./test-crfpmoc-unit
  ```

* **Protocol Modifications**: When editing ChromeOS EC Host Command structures
  in `fingerprint/driver/crfpmoc.h` or `crfpmoc.c`, ensure all fields sent to
  or received from the MCU are wrapped in `GUINT32_TO_LE()` / `GUINT32_FROM_LE()`.

### 2. Top-Row Keyboard Mapping (`HWDB`)

* **Testing Mappings**:

  ```bash
  sudo systemd-hwdb update
  sudo udevadm trigger --subsystem-match=input
  sudo evtest
  ```

* Ensure all HWDB properties start with a **single leading space** and match proper DMI strings (`cat /sys/class/dmi/id/product_name`).

### 3. Audio (ALSA / AVS for Chell)

Chell uses **Intel AVS** (`avs_ssm4567` Speakers, `avs_nau8825` Headphones, `avs_dmic` Mic, `avs_hdaudio` HDMI) — **not** SOF `sofrt5682`. See [audio/README.md](audio/README.md) and [audio/ucm/README.md](audio/ucm/README.md).

#### 3.1 UCM source

* Upstream AVS UCM is in `alsa-ucm-conf` (`Intel/avs/`). This repo **does not mirror** UCM; `audio/install-audio.sh` **patches** distro UCM: creates `conf.d/avs_*` fallbacks (incl. `AVS I2S *.conf`, `AVS DMIC.conf`, `AVS HDMI.conf`, and driver/DMI aliases), rewrites the stale `,1`/`,2` PCM indices to `,0` (kernel >= 6.16 exposes SSM4567/NAU8825/DMIC as device `0` only; legacy + stock `,1`/`,2` leaves PCM indices untouched and patches gain, while legacy + `,0` aborts at the PCM step), and patches the SSM4567 BootSequence Left/Right Master `255` -> `191` in the canonical top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` (never via a `conf.d` symlink; `python3 -I` strict top-level parser, rejects ALSA native `<...>` include directives everywhere outside `#` comments and quoted strings while top-level `Include` blocks remain out of scope, fail-closed on symlink/non-regular/unreadable/empty/binary/malformed files and ALSA dotted/prefixed/nested overrides, any `FixedBootSequence` not followed by `[`, nested `{}`/`[]`, `Include`/`If` in `BootSequence`, prefixed `cset`, and odd-backslash line continuations inside quoted `cset` arguments in top-level `BootSequence`; atomic staging + `mv -fT` [does not preserve xattrs/ACLs/hardlinks] + best-effort directory `fsync` + `dev/ino/size/uid/gid/mode/SHA-256` TOCTOU fingerprint checks incl. `expected_fp` around shipped-content checks; manifest-aware backup with `bootsequence_pkg_id` provenance [`ssm4567_bootsequence_pkg_matches_shipped`: `dpkg md5sums`/`rpm -Vf`/`pacman -Qkk` per-file tri-state shipped-content check for both pre-provenance legacy records lacking `bootsequence_pkg_id` and `rec_pkg != cur_pkg` transitions, atomic clear on `force=1`]). Card IDs resolve by exact driver name (`avs_ssm4567`, etc.) instead of hardcoded `-cSSM4567`. `install_audio()` runs card-scoped `alsactl init <card>` and gates steps 4–5 (PipeWire/WirePlumber restart, default-sink pin, post-restart Master re-verify, and completion banner) on verified safety; `fix_mixers()` pre-mutes and verifies all 4 Speaker/Boost switches `off` before setting/verifying Master `<= 191`, strictly checks `DSP Volume` readback, re-enables switches, runs card-scoped `alsactl store <card>` for SSM4567 only when re-enable succeeds (NAU8825/DMIC store independently), and sets `FIX_MIXERS_SSM_SAFE=1` only after `alsactl store <card>` succeeds or card absence is confirmed. After an `alsa-ucm-conf` update reverts Master to `255`, re-running `--install` force-refreshes the backup baseline before patching; when a newer package ships verified native `191` (incl. byte-identical upgrades detected via `bootsequence_pkg_id` and `ssm4567_bootsequence_pkg_matches_shipped`), re-running `--install` refreshes the baseline so `--uninstall` preserves it (manual/non-packaged byte-identical copies cannot be distinguished; `rec_pkg != cur_pkg` mismatches, indeterminate shipped-content checks on tracked or pre-provenance records, and unowned/indeterminate ownership leave the existing backup baseline intact and warn not to run `--uninstall` directly, whereas pre-provenance `cur_pkg_rc=0` + `ship_rc=1` silently stamps `bootsequence_pkg_id = cur_pkg`; running `--uninstall` without re-running `--install` first still restores the previously recorded baseline); when unchanged at the same package version and exact installer-patched copy, re-running is a no-op keeping the original `255` backup.
* Rule: **upstream first, patch second**; when upstream adds fallbacks, the patch becomes no-op.

#### 3.2 Verification flow

```bash
sudo ./audio/install-audio.sh --install   # patches UCM (PCM indices + SSM4567 BootSequence 255 -> 191), deploys 50-avs-chell.conf, mixers
./audio/diagnose-audio.sh                 # automated checks (PCM index, Dummy Output, volume, BootSequence/live Master 255)
alsaucm -c hw:SSM4567 dump text | grep Verb.HiFi # parses OK; NOT proof the PCM opens
wpctl status                              # sink: Built-in Speakers (SSM4567)
speaker-test -D plughw:SSM4567,0 -c2 -l1          # speakers (must be plughw + -c2)
bash tests/audio-ucm-pcm-index-test.sh    # hermetic CI regression: UCM PCM index & BootSequence (no root)
bash tests/diagnose-audio-test.sh         # hermetic CI regression: diagnose-audio.sh behavior (no root)
bash tests/audio-uninstall-test.sh        # hermetic CI regression: audio uninstall rollback (no root)
```

* In audio CI (`.github/workflows/audio-ci.yml`), `tests/audio-ucm-pcm-index-test.sh` and `tests/diagnose-audio-test.sh` run in both `C` and UTF-8 (`C.UTF-8`/`en_US.UTF-8`) locales (`bash -n` and `tests/audio-uninstall-test.sh` run on `C`), failing closed if neither UTF-8 locale is installed.

* Pitfall: `hw:SSM4567,0` only accepts 2ch; mono `aplay -D hw:SSM4567,0` fails — use `plughw:SSM4567,0`.
* WirePlumber priority: `50-avs-chell.conf` (2000 Headphones > 1500 Speakers > 500 HDMI).

#### 3.3 Diagnostics

See [audio/docs/diagnostics.md](audio/docs/diagnostics.md) for `wpctl`/`pw-dump`/`alsaucm`/`amixer name='DSP Volume'` SOP.

#### 3.4 Upstream

* Track `alsa-ucm-conf` AVS updates and kernel `CONFIG_SND_SOC_INTEL_AVS`. See [audio/docs/upstream.md](audio/docs/upstream.md).
* Re-run the installer after `alsa-ucm-conf` package updates: upgrades overwrite the patched HiFi files and reintroduce the failure, and may revert the top-level SSM4567 `Hewlett_Packard-Chell-1.0.conf` BootSequence Master to `255` (+24 dB, first step near full-scale) — re-running restores `191`, and `--check`/`diagnose-audio.sh` warn on `255`.

### 4. Documentation & GitHub Pages

* **Local preview**:

  ```bash
  pip install -r requirements-docs.txt
  mkdocs serve        # http://127.0.0.1:8000/hp-chromebook-13-g1-linux/
  mkdocs build --strict --site-dir site  # strict: broken links/nav fail
  ```

* **Add a page**: create `docs/<name>.md` (and `docs/zh-TW/<name>.md` for Traditional Chinese), add it to `mkdocs.yml` `nav` under both `en` and `zh-TW`. Assets go to `docs/assets/` (CC0) and styles to `docs/stylesheets/` (CC0).

* **First-time enablement (maintainers only)**: GitHub → Settings → Pages → Build and deployment → Source: **GitHub Actions**. After that, `push` to `main` auto-deploys via `.github/workflows/pages.yml` (build → upload artifact → deploy). PRs only build, never deploy.

* **Checks before PR**: `markdownlint-cli2 --config .markdownlint.yaml "**/*.md"` (ignores `site/`), `lychee --config lychee.toml "**/*.md"`, and `reuse lint` must pass. `site/` and `.cache/` are git-ignored.

### 5. Submitting Pull Requests

1. Fork the repository.
2. Create a feature branch (`git checkout -b feat/audio-improvement`).
3. Commit using Conventional Commits (`feat(audio): ...`, `fix(fingerprint): ...`, `docs: ...`).
4. Submit a Pull Request.
