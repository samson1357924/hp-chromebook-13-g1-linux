<!-- markdownlint-disable MD013 -->

# Keyboard Top-Row Mapping (HP Chromebook 13 G1)

ChromeOS devices feature dedicated top-row action keys instead of traditional
F1-F12 keys. Under standard Linux, these keys can be mapped either at the
kernel/hardware level using `systemd-hwdb` or at the input daemon level using
`keyd`. The default `systemd-hwdb` mapping emits ChromeOS/media actions only —
it does not emit F1-F10 by itself; those (and Search+Backspace → `Delete`) come
from the optional `keyd` config.

---

## 🎹 Top-Row Key Mapping Reference

| Physical Position | ChromeOS Icon | AT Scancode | Linux hwdb Keycode | Single press (default) | Hold Search/Meta (`keyd`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Top 1** | ◀ (Back) | `KEYBOARD_KEY_ea` | `KEY_BACK` | Back | `F1` |
| **Top 2** | ▶ (Forward) | `KEYBOARD_KEY_e9` | `KEY_FORWARD` | Forward | `F2` |
| **Top 3** | ⟳ (Refresh) | `KEYBOARD_KEY_e7` | `KEY_REFRESH` | Refresh | `F3` |
| **Top 4** | ⛶ (Fullscreen) | `KEYBOARD_KEY_91` | `KEY_F11` | Fullscreen (`F11`) | `F4` |
| **Top 5** | ⧉ (Overview) | `KEYBOARD_KEY_92` | `KEY_SCALE` | Overview / Scale | `F5` |
| **Top 6** | 🔅 (Brightness Down) | `KEYBOARD_KEY_ee` | `KEY_BRIGHTNESSDOWN` | Brightness Down | `F6` |
| **Top 7** | 🔆 (Brightness Up) | `KEYBOARD_KEY_ef` | `KEY_BRIGHTNESSUP` | Brightness Up | `F7` |
| **Top 8** | 🔇 (Mute) | `KEYBOARD_KEY_a0` | `KEY_MUTE` | Mute | `F8` |
| **Top 9** | 🔉 (Volume Down) | `KEYBOARD_KEY_ae` | `KEY_VOLUMEDOWN` | Volume Down | `F9` |
| **Top 10** | 🔊 (Volume Up) | `KEYBOARD_KEY_b0` | `KEY_VOLUMEUP` | Volume Up | `F10` |
| **Search / Launcher** | 🔍 (Search) | `KEYBOARD_KEY_db`¹ | `KEY_LEFTMETA`¹ | Super/Meta | — (the modifier itself) |
| **Backspace** | ⌫ (Backspace) | —² | —² (not remapped) | Backspace | `Delete` |

¹ Kernel `atkbd` default (`db` → `KEY_LEFTMETA`); the repo hwdb has no `db` entry.
² Backspace is not a top-row `hwdb` key (the repo hwdb has no Backspace entry,
so the kernel default applies, and keyd `[main]` has no Backspace binding):
plain Backspace stays Backspace; only the `keyd` `[meta:M]` layer maps it to
`Delete` while Search/Meta is held (see "Delete (forward delete) from
Backspace" under Option 2 below).

The "Single press (default)" column is the `hwdb` action without `keyd`:
top-row keys stay ChromeOS/media actions and Search is plain Super/Meta.
The optional `keyd` config makes Search Meta/Super immediately from key-down
while it is held, so Search+top-row emits F1-F10 in either release order (fast
chords included) with no CapsLock and no media key. A Search tap shorter than
200 ms with no other key pressed while Search is down also emits CapsLock; at
200 ms or longer, or after any other key press, it does not. Such a tap still
emits a transient Super/Meta press+release before CapsLock, so keyd wraps the
Meta release in a Ctrl press/release (modifier guard: Ctrl down → Meta up →
Ctrl up) which reduces the chance a desktop treats it as a bare Super tap; the guard cannot apply
if Ctrl is already held, but the tap still emits CapsLock.
A top-row key pressed alone keeps its media/action key. In the same Meta layer,
holding Search/Meta and pressing Backspace emits `Delete` (forward delete);
plain Backspace alone stays Backspace.

---

## 🛠️ Implementation Options

### Option 1: systemd-hwdb (Recommended & Default)

Zero daemon overhead, low latency, native kernel input mapping. This is the
default mapping: Back, Forward, Refresh, Fullscreen (`KEY_F11`), Overview/Scale,
Brightness Down/Up, Mute and Volume Down/Up — no F1-F10 are emitted by `hwdb`
alone.

```bash
chmod +x keyboard/install-keyboard.sh
./keyboard/install-keyboard.sh
```

**Options**:

* `./keyboard/install-keyboard.sh --check` : Check if hwdb is deployed.
* `./keyboard/install-keyboard.sh --dry-run` : Preview operations.
* `./keyboard/install-keyboard.sh --uninstall` : Revert hwdb changes.

---

### Option 2: `keyd` Daemon (optional — F1-F10 and Delete via Search/Meta hold)

`keyboard/keyd/cros.conf` makes the **Search key** act as **CapsLock on tap**
and **Super/Meta on hold**: it is `overload(meta, capslock)` in `[main]` with
`[global] overload_tap_timeout = 200`, so a tap emits CapsLock and holding
Search enters the Meta layer that carries both the F1-F10 top-row mappings
below and Search+Backspace → `Delete`. Search is Meta/Super immediately from key-down
while held, and Search+top-row produces `F1-F10` as listed in the table above
in either release order (fast chords included), with no CapsLock and no media
key. A tap shorter than 200 ms with no other key pressed while Search is down
also emits CapsLock; at 200 ms or longer, or after any other key press, it
does not. The tap's transient Super/Meta press+release has its Meta release
wrapped in a Ctrl press/release (modifier guard: Ctrl down → Meta up → Ctrl up)
which reduces the chance a desktop treats it as a bare Super tap; the guard cannot apply if Ctrl is
already held, but the tap still emits CapsLock. F11 is outside
this F1-F10 implementation: a single press keeps the Fullscreen action (hwdb
reports `KEY_F11`), and the same key yields `F4` only while Search/Meta is held.

`k:0001:0001` in `[ids]` scopes keyd to the AT keyboard vendor/product pair
(the internal keyboard on Chell). It is not a Chell DMI identity: USB/Bluetooth
external keyboards have different ids and keep their own config. Any other AT
keyboard advertising `0001:0001` (PS/2, uinput, ...) would also match. Because the hwdb maps
scancode `0x91` to `KEY_F11`, keyd sees the Fullscreen key as `f11` — hence
`f11 = f4` in the `[meta:M]` section instead of a name like `fullscreen`.

#### Delete (forward delete) from Backspace

| Chord | Result | Status in `keyboard/keyd/cros.conf` |
| :--- | :--- | :--- |
| Hold Search/Meta + Backspace | `Delete` (forward delete) | **Active by default** in the optional `keyd` config: `backspace = delete` in `[meta:M]`, alongside Search+top-row → F1-F10. Plain Backspace alone stays Backspace (`[main]` has no Backspace binding). |
| **Left Alt + Backspace** | `Delete` (ChromeOS-style forward delete) | **Optional, inactive by default**: uncomment both lines, `# [alt:A]` and `# backspace = delete`. It can coexist with the Search binding above. Right Alt/AltGr is unchanged: `[alt:A]` binds `leftalt` only; `rightalt` is the `altgr` layer and is not enabled (the `rightalt-backspace-passthrough` fixture on the enabled config pins this). |

Why the Search chord works: Search is `overload(meta, capslock)` with
`[global] overload_tap_timeout = 200` — tap Search for CapsLock, hold it to
enter the Meta layer (`[meta:M]`) where both the F1-F10 mappings and
`backspace = delete` live.

Trade-off of the optional Left Alt block: in terminals Left
Alt+Backspace normally deletes the previous word; enabling it overrides
that system-wide on the internal keyboard (the config is scoped to
`k:0001:0001`). To enable or revert it (or to add the Search chord to an
existing installation), follow "Updating an existing installation" in
the new subsection below, after step 9 — never edit a live file under
`/etc/keyd/` directly.

0. Prerequisites: install `keyd`, apply the hwdb top-row mapping first (the
   keyd config binds hwdb key names), and run every command from the repo root:

   ```bash
   # Ubuntu / Debian
   sudo apt install -y keyd  # or build from https://github.com/rvaiya/keyd
   # Arch Linux
   sudo pacman -S keyd
   # Fedora / other distros: no official keyd package - check your distro
   # repo or build from source: https://github.com/rvaiya/keyd

   ./setup.sh --keyboard   # or ./keyboard/install-keyboard.sh
   ```

   Run these blocks in a subshell (`( ... )`) or a dedicated root shell: an
   `exit 1` (for example after a failed check) closes the shell it runs in.

1. Record the prior service state - rollback (step 7) needs it:

   ```bash
   was_enabled=$(systemctl is-enabled keyd 2>/dev/null || true)
   was_active=$(systemctl is-active keyd 2>/dev/null || true)
   printf 'was_enabled=%s was_active=%s\n' "$was_enabled" "$was_active"
   # one of: enabled+active, enabled+inactive, disabled+active, disabled+inactive
   # in a fresh shell, re-enter the printed values before the rollback
   ```

2. Read-only inspection:

   ```bash
   ls -l /etc/keyd/
   sudo grep -rn --include='*.conf' -e '\[ids\]' -e '0001' -e '^[[:space:]]*\*' /etc/keyd/ || true
   sudo grep -rn '^[[:space:]]*include ' /etc/keyd/ || true
   ```

   Inspect every match:

   * keyd applies exactly **one** config per device (there is no merging
     across files).
   * Explicit device ids in different files have equal rank: readdir order
     decides the winner. `keyd check` cannot detect this.
   * A wildcard-only `default.conf` (an `[ids]` entry of `*`) does **not**
     conflict: an explicit id (rank 2) beats a wildcard (rank 1) - leave it in
     place.
   * `include <file>` directives can pull `[ids]` from files outside
     `/etc/keyd`. If an included file explicitly matches `0001:0001`, prefer
     editing that included file (remove only the matching id line). An
     exclusion such as `-<full-internal-id>` in the including config only wins
     if it appears BEFORE the `include` line (keyd returns on the first
     match); do not delete the included file. If you edit a file outside
     `/etc/keyd`, back it up yourself: the snapshot covers only `/etc/keyd`.

3. Snapshot the whole directory BEFORE any modification: both the simple and
   the migration path need it for rollback. Use a unique directory and abort if
   it fails:

   ```bash
   snap=$(sudo mktemp -d /etc/keyd.bak.XXXXXXXX) || { echo "snapshot dir failed; nothing changed" >&2; exit 1; }
   sudo cp -aT /etc/keyd "$snap" || { sudo rm -rf "$snap"; echo "snapshot failed; nothing changed" >&2; exit 1; }
   sudo touch "$snap/.complete"
   echo "Snapshot: $snap"   # record this path for rollback
   ```

   `mktemp` guarantees a unique path; a timestamp can repeat within the same
   second, and `cp -a` would then nest a second copy. Never `rm -rf` an older
   snapshot. The `.complete` marker is written only after a successful copy;
   rollback refuses a snapshot without it.

4. Decision gate:

   * `/etc/keyd/chell.conf` already exists -> **STOP**, do not overwrite it.
     Compare it first:

     ```bash
     diff keyboard/keyd/cros.conf /etc/keyd/chell.conf
     ```

     No output means it is already installed; any output means it is
     customized: keep the customization and merge deliberately (step 5b).
   * No other file explicitly matches the internal keyboard (no `0001`
     prefix entry and no include that supplies one) -> simple install
     (step 5a).
   * Another file explicitly matches `0001`, `0001:0001` or the full id (or
     an included file does) -> deliberate migration (step 5b). An exclusion
     line (`-<id>`) is not an ownership claim: inspect it, do not delete it.

5. Install:

   a. Simple install (no existing `chell.conf`, no other explicit match):

      ```bash
      [ ! -e /etc/keyd/chell.conf ] || { echo "chell.conf exists; use the migration path" >&2; exit 1; }
      sudo -v || { echo "sudo failed" >&2; exit 1; }

      # Supplementary preflight only: keyd monitor (step 5b(1)) and the
      # current-invocation journal (step 6) are authoritative.
      # An exclusion line (leading -) is reported for inspection, not removed.
      if matches=$(sudo grep -rnE --include='*.conf' '^[[:space:]]*-?(k:)?0001(:0001(:[0-9a-fA-F]+)?)?([[:space:]]|$)' /etc/keyd/); then
        printf '%s\n' "$matches"
        echo "another config references the internal keyboard (inspect any - exclusion); use the migration path" >&2; exit 1
      else
        status=$?
        [ "$status" -eq 1 ] || { echo "keyd config inspection failed (grep exit $status); stopping" >&2; exit 1; }
      fi

      if includes=$(sudo grep -rnE '^[[:space:]]*include[[:space:]]' /etc/keyd/); then
        printf '%s\n' "$includes"
        echo "include directives found: inspect the included files first; stopping" >&2; exit 1
      else
        status=$?
        [ "$status" -eq 1 ] || { echo "keyd config inspection failed (grep exit $status); stopping" >&2; exit 1; }
      fi

      # package binary on Debian/Ubuntu (the service is still `keyd`), else a source build
      if command -v keyd.rvaiya >/dev/null; then
        keyd.rvaiya check keyboard/keyd/cros.conf || { echo "check failed; not installing" >&2; exit 1; }
      elif command -v keyd >/dev/null; then
        keyd check keyboard/keyd/cros.conf || { echo "check failed; not installing" >&2; exit 1; }
      else
        echo "keyd not found" >&2; exit 1
      fi

      sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf || { echo "install failed; not activating" >&2; exit 1; }
      if ! sudo systemctl enable keyd || ! sudo systemctl restart keyd; then
        echo "activation failed; roll back (step 7)" >&2; exit 1
      fi
      ```

      `keyd check` is syntax-only: it cannot detect duplicate or equal-rank ids
      across files (step 2), so the journal check in step 6 is still required.
      Both forms require keyd >= 2.6. `keyd.rvaiya` is the Debian/Ubuntu
      **package** binary; a source build installs `keyd`
      (`/usr/local/bin/keyd`), so `keyd check ...` applies there. Ubuntu 26.04
      ships keyd 2.5.0: there the command prints usage and exits 0 **without
      validating anything** - see the fallback in step 8. The grep guard above
      is supplementary: it recognizes bare, prefixed, full and exclusion ids
      and stops on include directives or inspection errors, but it cannot
      resolve includes or runtime ids. `keyd monitor` (step 5b(1)) and the
      match line in the current invocation (step 6) are authoritative.

   b. Deliberate migration (another keyd config explicitly matches the
      internal keyboard). This path changes several files: stage and validate
      every change first, then apply them in one window. A failed
      pre-activation check leaves the live files untouched; a failure after
      activation needs the rollback in step 7.

   **1) Identify the exact internal device id**: a broad id such as `0001` or
   `0001:0001` can match other devices too, so record the FULL
   `<vendor>:<product>:<uid>`:

   ```bash
   sudo systemctl stop keyd
   sudo keyd.rvaiya monitor   # Debian/Ubuntu package
   # or: sudo keyd monitor    # source build or other distros
   # press Search and a top-row key; record the FULL id, e.g. 0001:0001:1a2b3c4d
   ```

   Exit `monitor` with Ctrl-C, then start the service in a SEPARATE block
   (Ctrl-C can discard the rest of a pasted block):

   ```bash
   sudo systemctl start keyd
   ```

   `keyd monitor` is authoritative for this id; the grep guard in step 5a is
   only supplementary.

   **2) Decide ownership without dropping other devices**: keep a broad entry
   (e.g. `k:0001`) if another device may rely on it, and add an ORDERED
   exclusion for the internal device BEFORE it in that file's `[ids]` (keyd
   checks ids in order; an exclusion returns no-match for that config):

   ```text
   [ids]
   # internal Chell keyboard, full id from step 1
   -0001:0001:1a2b3c4d
   # kept: other 0001 devices still match
   k:0001
   ```

   keyd does not support trailing comments in `[ids]`: `#` is only a comment
   at the start of a line. Use the full id: a shorter exclusion such as
   `-0001:0001` would also drop any other device with that prefix, and the uid
   is derived from the device name/capabilities, so re-verify the full id
   after kernel or driver updates. Repeat for every other file that may
   match. Only remove a single id line when it matches the internal device and
   nothing else could depend on it.
   Never delete the whole `[ids]` section or the file: keep every other id and
   binding. If an `include` supplies the matching `[ids]`, edit the included
   file, or put the exclusion BEFORE the `include` line (keyd returns on the
   first match).

   **3) Stage EVERY file that will change** - live files stay untouched:

   ```bash
   changed=(/etc/keyd/default.conf)   # every live file you will change
   : "${snap:?set snap from step 3}"   # e.g. snap=/etc/keyd.bak.XXXXXXXX
   printf '%s\n' "${changed[@]}" | sudo tee "$snap/changed.list" >/dev/null
   for f in "${changed[@]}"; do
     [ ! -e "$f.staged" ] || { echo "$f.staged exists; move it away first" >&2; exit 1; }
     sudo cp -a "$f" "$f.staged" || { echo "staging $f failed; nothing changed" >&2; exit 1; }
   done
   sudoedit /etc/keyd/default.conf.staged   # add the exclusion line here
   ```

   Stage the Chell config too: start from an existing `chell.conf` (merge the
   still-needed repo bindings) or from the repo config:

   ```bash
   [ ! -e /etc/keyd/chell.conf.staged ] || { echo "chell.conf.staged exists; move it away first" >&2; exit 1; }
   if [ -e /etc/keyd/chell.conf ]; then
     sudo cp -a /etc/keyd/chell.conf /etc/keyd/chell.conf.staged || { echo "staging chell.conf failed; nothing changed" >&2; exit 1; }
   else
     sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf.staged
   fi
   sudoedit /etc/keyd/chell.conf.staged   # merge the needed bindings here
   ```

   **4) Validate EVERY staged candidate** - nothing live has changed yet:

   ```bash
   : "${changed[0]:?set changed=(...) from step 5b(3)}"

   # keyd check only WARNS about an unresolved include and still exits 0:
   # verify every include target exists before validating.
   for f in "${changed[@]}" /etc/keyd/chell.conf; do
     dir=$(dirname "$f")
     while read -r inc; do
       [ -n "$inc" ] || continue
       if ! sudo test -e "$dir/$inc" \
         && ! sudo test -e "/usr/share/keyd/$inc" \
         && ! sudo test -e "/usr/local/share/keyd/$inc"; then
         echo "unresolved include '$inc' in $f.staged; stopping" >&2; exit 1
       fi
     done < <(sudo awk '$1 == "include" { print $2 }' "$f.staged")
   done

   check_keyd() {
     if command -v keyd.rvaiya >/dev/null; then keyd.rvaiya check "$1"
     elif command -v keyd >/dev/null; then keyd check "$1"
     else echo "keyd not found" >&2; return 1
     fi
   }
   for f in "${changed[@]}" /etc/keyd/chell.conf; do
     check_keyd "$f.staged" || { echo "check failed for $f.staged; nothing live changed" >&2; exit 1; }
   done
   ```

   `keyd check` is syntax-only: it cannot detect duplicate or equal-rank ids
   across files (step 2), so step 6 is still required. It also only warns about
   an unresolved `include` (exit 0), which is why the loop above checks the
   targets first. Both forms require keyd >= 2.6; on keyd < 2.6 this gate
   cannot validate anything - see step 8. If a file uses `include`, `keyd
   check` resolves it relative to the checked file's directory, so validate
   staged includes from a scratch copy of `/etc/keyd` with the staged names in
   place, or treat them as post-activation.

   **5) Apply all staged files in ONE window and restart**:

   ```bash
   : "${changed[0]:?record the files you changed}"
   # fresh shell: mapfile -t changed < <(sudo cat "$snap/changed.list")
   : "${snap:?set snap from step 3}"
   printf '%s\n' "${changed[@]}" | sudo tee "$snap/changed.list" >/dev/null
   for f in "${changed[@]}" /etc/keyd/chell.conf; do
     [ -e "$f.staged" ] || continue   # e.g. chell.conf already handled via changed
     sudo mv "$f.staged" "$f" || { echo "apply failed at $f; roll back (step 7)" >&2; exit 1; }
   done
   if ! sudo systemctl enable keyd || ! sudo systemctl restart keyd; then
     echo "activation failed; roll back (step 7)" >&2; exit 1
   fi
   ```

   **6) Verify and roll back on ANY failure**: run step 6. On a restart error,
   a parse error, or a wrong match line, restore every changed file from the
   snapshot immediately (step 7), restart, and verify again. Step 7 restores
   `chell.conf` plus every file in `changed` that is under `/etc/keyd`;
   files outside it are SKIPPED, so back them up yourself before editing.

6. Verify the CURRENT invocation (not an old journal match):

   ```bash
   journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)" | grep -E 'DEVICE: (match|ignoring)|[Ee]rror|failed'
   ```

   Expect `match 0001:0001:... /etc/keyd/chell.conf (AT Translated Set 2 keyboard)`.
   If another file matched, inspect it and remove only the conflicting match
   (the same migration approach as step 5b); do not move whole files blindly.

7. Rollback - restore the files and the service state recorded earlier:

   a. Require the snapshot and restore every changed file (a file that did not
      exist then is removed again). Without a snapshot, refuse to delete
      anything:

      ```bash
      snap=/etc/keyd.bak.XXXXXXXX   # the path printed in step 3
      [ -d "$snap" ] && sudo test -e "$snap/.complete" || { echo "snapshot missing or incomplete: $snap; restore the live files from your own backup by hand" >&2; exit 1; }

      # The changed array does not survive a fresh shell or reboot: recover
      # the list persisted during staging.
      if sudo test -e "$snap/changed.list"; then
        mapfile -t changed < <(sudo cat "$snap/changed.list")
      else
        echo "WARNING: $snap/changed.list is missing: files you changed may NOT be restored; inspect /etc/keyd by hand" >&2
      fi
      restore_files=(/etc/keyd/chell.conf ${changed[@]+"${changed[@]}"})
      for f in "${restore_files[@]}"; do
        case "$f" in
          /etc/keyd/*)
            rel=${f#/etc/keyd/}
            if sudo test -e "$snap/$rel"; then
              sudo cp -a "$snap/$rel" "$f"
            else
              sudo rm -f "$f"
            fi
            ;;
          *)
            echo "SKIP $f: outside the snapshot; restore it from your own backup" >&2
            ;;
        esac
      done
      for f in "${restore_files[@]}"; do
        sudo rm -f "$f.staged"   # staged copies were never active
      done
      ```

      If there is no usable snapshot (for example it was deleted after the
      procedure), do **not** delete anything: without one you cannot know the
      original bytes. Restore the live files from your own backup or re-create
      the edited `[ids]` lines by hand, then restore the service state by hand.

   b. Restore the service state recorded in step 1 (all four cases):

      ```bash
      : "${was_enabled:?record it in step 1}"   # from `systemctl is-enabled keyd`
      : "${was_active:?record it in step 1}"    # from `systemctl is-active keyd`
      case "${was_enabled}-${was_active}" in
        enabled-active)    sudo systemctl enable keyd && sudo systemctl restart keyd ;;
        enabled-inactive)  sudo systemctl enable keyd && sudo systemctl stop keyd ;;
        disabled-active)   sudo systemctl disable keyd && sudo systemctl restart keyd ;;
        disabled-inactive) sudo systemctl stop keyd && sudo systemctl disable keyd ;;
        *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2 ;;
      esac
      ```

   c. Do not delete an older snapshot. `sudo rsync -a --delete --exclude='/.complete' --exclude='/changed.list' "${snap:?set snapshot path}/" /etc/keyd/` gives exact state as a last resort only: it deletes files created after the snapshot, so review it first (it is not required). See [docs/UNINSTALL.md](../docs/UNINSTALL.md) for the rollback section.

8. keyd < 2.6 fallback (`check` does not validate): on keyd 2.5 `check`
   prints usage and exits 0, so the pre-activation gate in step 5 cannot
   protect you. This is an UNAVOIDABLE post-activation fallback: unlike keyd
   >= 2.6, the config is live before you can find out whether it parses. Apply
   every staged file, restart, and immediately inspect the current invocation;
   roll back (step 7) on any error:

   ```bash
   # staged files are never read by keyd: move every candidate into place first
   # (in a fresh shell, set changed=(...) as in step 5b)
   for f in ${changed[@]+"${changed[@]}"} /etc/keyd/chell.conf; do
     [ -e "$f.staged" ] || continue
     sudo mv "$f.staged" "$f"
   done
   sudo systemctl restart keyd || { echo "activation failed; roll back (step 7)" >&2; exit 1; }
   journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"
   ```

   Roll back immediately on any error (step 7). Keep a second TTY/root shell
   open. keyd's panic sequence (hold `Backspace` + `Escape` + `Enter`) is an
   **emergency stop only**: it does not restore files, and while the service
   stays enabled the bad config returns on the next start or boot.

9. Device discovery with a stopped daemon: the migration path does this first
   (step 5b(1)) - it stops `keyd`, runs `keyd monitor`, and starts it again.
   Use the FULL id it prints in `[ids]` only if strictly needed - it is
   hardware/kernel-specific.

X11 users may need to reapply `setxkbmap` after restarting `keyd`.

#### Updating an existing installation — Search+Backspace → `Delete` and the optional Left Alt block

Use this subsection to add Search+Backspace → `Delete` to an
installation made before that binding existed, to enable or revert the
optional Left Alt block, or both. Existing installs do **not** get new
bindings automatically. Do not edit any live file under `/etc/keyd/`
directly, and do not copy the repo `cros.conf` over an existing or
customized config: preserve the local bindings in the owning file.

* Follow steps 0–4 first: record the prior service state (step 1),
  inspect ownership, includes and the sole-owner question (step 2), and
  take a **new** unique snapshot (step 3; an install-time snapshot does
  not cover today's file).
* Identify the one owning config the current invocation matches for
  `0001:0001` (the method in step 6); stage only that owning file as
  `<file>.staged` (step 5b(3)). Never create a second explicit device
  match or a second file claiming the same device.
* In the staged copy only: add `backspace = delete` to `[meta:M]` if the
  Search chord is missing, and/or uncomment exactly the two lines
  `# [alt:A]` and `# backspace = delete` for the Left Alt opt-in (Right
  Alt/AltGr stays unchanged).
* Validate the staged candidate with the version-appropriate binary:
  `keyd.rvaiya check` on Debian/Ubuntu, `keyd check` for source builds,
  keyd >= 2.6 only. On keyd < 2.6 (for example Ubuntu 26.04 / 2.5.0,
  where `check` exits 0 without validating anything) use the step 8
  post-activation fallback instead, with the new snapshot in hand and a
  second TTY/root shell open.
* Activate the staged file (step 5b(5) / step 8), verify the **current**
  invocation still matches the same owning file (step 6), and test
  Search+Backspace, Left Alt+Backspace (if enabled) and plain Backspace.
  Roll back (step 7) on any error.
* To revert, use the same workflow on a staged copy with the two Left Alt
  lines re-commented and/or the `[meta:M]` `backspace = delete` line
  removed to disable Search Delete: validate, activate, re-verify, and
  roll back (step 7) on any error.

---

## 💡 Keyboard Backlight (Verified 2026-08-29)

Driver `cros_kbd_led_backlight` (via `cros_ec_lpcs` / `GOOG0002:00`) exposes:

```text
/sys/class/leds/chromeos::kbd_backlight/{brightness,max_brightness,trigger}
  max_brightness=100, trigger=[none] ...
```

* **Manual**: `echo 50 | sudo tee /sys/class/leds/chromeos::kbd_backlight/brightness` or `c640-ec-control kblight 50`
* **GNOME (Wayland)**: `busctl --user get-property org.gnome.SettingsDaemon.Power /org/gnome/SettingsDaemon/Power org.gnome.SettingsDaemon.Power.Keyboard Brightness` and `StepUp/StepDown/Toggle` (+5/step, Toggle=0). Quick Settings slider appears automatically.
* **Persistence**: `systemd-backlight@leds:chromeos::kbd_backlight.service` saves to `/var/lib/systemd/backlight/...:leds:chromeos::kbd_backlight`
* **Permissions**: `ec/61-chromeos-kbd-backlight.rules` (`TAG+="uaccess"` + `GROUP plugdev MODE="0660"`) deployed via `./ec/install-ec.sh`; script falls back to `sudo tee` if not writable.

Verify:

```bash
ls -l /sys/class/leds/chromeos::kbd_backlight/  # should exist
cat /sys/class/leds/chromeos::kbd_backlight/max_brightness  # 100
cat /sys/class/leds/chromeos::kbd_backlight/brightness
c640-ec-control status | grep -A2 "Keyboard Backlight"
busctl --user call org.gnome.SettingsDaemon.Power /org/gnome/SettingsDaemon/Power org.gnome.SettingsDaemon.Power.Keyboard StepUp
```

## 🧪 Verification & Testing

The default `hwdb` mapping and the optional `keyd` F1-F10/Delete layer appear on
different input devices, so verify them separately. The Delete chords are
covered by both the static config test
(`bash tests/keyboard-keyd-test.sh`, 230 checks; Delete is additionally
static-tested) and the keyd `test-io` behavior fixtures. On the default
config, the suite in `tests/keyd/` passes 20 fixtures on keyd v2.6.0
(CI/local), including `search-backspace-delete`,
`search-backspace-delete-fast`,
`search-backspace-delete-search-released-first`,
`search-backspace-delete-no-stuck-modifier`, `backspace-alone` and
`alt-backspace-passthrough`. The last of these proves the inactive
default only: on the default config Left Alt+Backspace passes through
with no `Delete`. The enabled Left Alt block is exercised separately,
on a temporary uncommented config, by the 5-fixture suite in
`tests/keyd-alt-enabled/` (`alt-backspace-delete`,
`alt-shortcut-passthrough`, `alt-backspace-delete-no-stuck`,
`alt-backspace-delete-alt-released-first`,
`rightalt-backspace-passthrough`) — reported separately and never merged
into the default 20 — plus 2 coexistence re-runs on that enabled config
(`search-backspace-delete`, `backspace-alone`). The same expanded matrix
was also verified locally on 2026-12-09 on the keyd v2.5.0 harness (both
suites); CI runs v2.6.0 only. Test-io covers the F1-F10 layer and the
Delete chords as described above; no `evtest` capture,
physical-keypress, or live-daemon verification is claimed for Delete.

**1. Default `hwdb` top-row keycodes** — stop `keyd`, then use `evtest` on the
physical keyboard:

```bash
sudo systemctl stop keyd 2>/dev/null || true
sudo evtest
# Select "AT Translated Set 2 keyboard" and press the top-row keys:
# KEY_BACK / KEY_FORWARD / KEY_REFRESH / KEY_F11 / KEY_SCALE / brightness / mute / volume.
```

This confirms only the default ChromeOS/media mapping: `hwdb` alone does not
emit F1-F10. The `2>/dev/null || true` suffix makes the stop harmless when
`keyd` was never installed.

**2. Optional `keyd` F1-F10/Delete** — start `keyd` and observe its virtual
keyboard while Search/Meta is held (the `evtest` procedure below is for
observing the F1-F10 top-row layer; per the note above, test-io covers the
F1-F10 layer and the Delete chords on the default config (20 fixtures) and,
separately, the enabled Left Alt block on a temporary uncommented config
(5 fixtures, +2 coexistence re-runs), and Delete is additionally
static-tested — no `evtest` capture, physical-keypress, or live-daemon
verification is claimed for Delete):

```bash
sudo systemctl start keyd
sudo evtest
# Select "keyd virtual keyboard", hold Search/Meta and press a top-row key → F1-F10.
# Alternatively:
#   keyd.rvaiya monitor   # Debian/Ubuntu package
#   keyd monitor         # source build or other distros
```

Once `keyd` grabs the internal keyboard, those events no longer appear on
`AT Translated Set 2 keyboard`. Search is Meta/Super immediately from key-down
while held, and Search+top-row produces F1-F10 in either release order (fast
chords included), with no CapsLock and no media key.
