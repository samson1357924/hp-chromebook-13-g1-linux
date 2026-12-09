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
     (The sole exception is the Updating subsection below, and only when
     `chell.conf` is the identified sole owner and the update is made in
     a staged copy.)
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
   The Updating subsection below parameterizes this expected match file
   by `$owner`; the example above is the `chell.conf`-owner case.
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
This subsection is self-contained and owner-only: it stages, validates,
activates, verifies and (on error) rolls back **only** the one owning
file. It never creates a second `chell.conf`, never adds an exclusion
for a simple update, and never runs the step 5b(5) or step 8 activation
loops for an update (both loops also promote a stale
`chell.conf.staged`).

* **Exception to the step 4 gate, and steps 0-3 first.** Follow steps
  0-3 first (NOT "0-4"): record the prior service state (step 1),
  inspect ownership, includes and the sole-owner question (step 2),
  and take a **new** unique snapshot (step 3; an install-time snapshot
  does not cover today's file). The step 4 gate still applies to
  installing, overwriting or creating `chell.conf`. The sole
  exception is this subsection, and only as a staged in-place update
  of the identified sole owner below: never run a step 5a install
  block to update, and never create `chell.conf` or add an exclusion
  line for a simple update.
* **Sole owner.** Identify the one file that owns the internal
  keyboard for `0001:0001`. If `was_active` is `active`, use live
  evidence (the method in step 6): exactly one current-invocation
  `match` line for the internal keyboard must name `$owner`. Zero or
  multiple such lines, or a match line naming a file outside
  `/etc/keyd/`, means there is no sole owner here. If `was_active`
  is `inactive`, use static evidence (step 2): exactly one file in
  `/etc/keyd/` positively and explicitly claims the internal keyboard
  (a `0001:0001`, `k:0001:0001` or full-id entry, or an `include`
  that supplies one — but see the include rule below); call it the
  "static owner, live result unverified". No other file may be an
  equal-rank competitor: another file with a positive explicit entry
  for the same device is a competitor, so STOP for this subsection
  and use the step 5b migration instead. A wildcard-only other file
  and exclusion-only lines are **not** competitors: inspect them,
  leave them in place, and delete neither.
* **`chell.conf` cases.** If `chell.conf` is `$owner`, proceed with
  this subsection (staged copy only). If `chell.conf` exists but is
  not `$owner`, STOP: use the deliberate device-scope migration
  (step 5b(1)-(2), then the rest of step 5b). If `chell.conf` is
  absent and another file is `$owner`, proceed only if the scope
  check below passes; do not create `chell.conf` (or an exclusion)
  for this update. If there is no owner at all, this subsection does
  not apply: return to step 4 (fresh install in step 5a, or the
  migration in step 5b).
* **Scope prerequisite (owner-only check).** Set `owner` to the
  tentative sole owner, then print its `[ids]` section and its
  `include` lines:

  ```bash
  owner=/etc/keyd/default.conf   # EDIT: tentative owner; quote if spaces
  sudo awk '/^[[:space:]]*\[ids\][[:space:]]*$/{n=1; print; next} /^[[:space:]]*\[/{n=0} n' "$owner"
  sudo grep -n '^[[:space:]]*include[[:space:]]' "$owner" || true
  ```

  Judge the printed `[ids]` section with the include rule below
  (comment and blank lines are not entries). **PASS** only if there
  is at least one positive entry and **every** positive entry is
  exactly `0001:0001`, `k:0001:0001`, or the full internal id
  `0001:0001:<uid>` (`<vendor>:<product>:<uid>` form, likewise
  `k:`-prefixed). Exclusion lines (`-<id>`) may exist: inspect them,
  do not delete them; they are neither positive entries nor
  competitors. **STOP** for this subsection and use the step 5b
  scope migration instead on: a `*` entry, a vendor-only entry such
  as `0001` or `k:0001`, any other vendor:product or full id, any
  unrecognized positive entry, no `[ids]` section, or no positive
  entry. The repo form `k:0001:0001` is scoped enough to PASS here:
  it can still match any other AT keyboard advertising `0001:0001`
  (PS/2, uinput, ...) — that residual caveat is restated under
  Option 2 above and is **not** a STOP for an in-place update.
* **Include rule.** For every `include` line printed above, STOP
  for this subsection (use the step 5b migration / deliberate
  handling instead) if any included file supplies an `[ids]`
  section or a section to be edited (`[main]`, any
  meta-equivalent layer — bare `[meta]` or any suffixed
  `[meta...]` header — or any alt-equivalent layer — bare
  `[alt]` or any suffixed `[alt...]` header), or if an include
  is unresolved. An unrelated
  resolvable include may stay: for example, an included file that
  supplies only `[global]` and that you do not edit — staging in
  the same directory preserves its resolution, and, on the >= 2.6
  path, the validation block below checks that each target exists
  (the < 2.6 path is prose-inspection-gated above, plus the
  post-activation journal check and rollback below). An owner outside
  `/etc/keyd/`, or an owner that is a symlink, is likewise a STOP
  for this subsection (the setup block below guards both):
  neither the snapshot nor the rollback here covers such a file.
* **Service preservation — never enable here.** This update never
  runs `systemctl enable`. Restart only if `was_active` is
  `active`. The four recorded cases are:

  * `enabled` + `active`: restart in the activation block; ends
    `enabled` + `active`; verify now (verify block below) — at
    verify time, not on the recorded value alone: if `keyd` is no
    longer active then, the verify block fails and you roll back.
  * `enabled` + `inactive`: checked move only, do not start; ends
    `enabled` + `inactive`; **NOT verified** at activation —
    verification is deferred until the next start, where the
    verify block judges the then-current state (see below).
  * `disabled` + `active`: restart only, never enable; ends
    `disabled` + `active`; verify now (verify block below) — at
    verify time, not on the recorded value alone: if `keyd` is no
    longer active then, the verify block fails and you roll back.
  * `disabled` + `inactive`: checked move only, do not start or
    enable; ends `disabled` + `inactive`; **NOT verified** at
    activation — verification is deferred until the next start,
    where the verify block judges the then-current state (see
    below).

  Any other `was_enabled`/`was_active` value (`masked`, `static`,
  `failed`, empty, ...) is unexpected: STOP before staging or
  activating and re-record the state (step 1) first. The recorded
  `was_enabled`/`was_active` values are immutable historical
  rollback state: never overwrite them to make a later check pass
  (changing `was_active` to `active` to force verification would
  corrupt the rollback state, and is not needed — the verify
  block reads the current state separately). Deferred-case
  honesty: when the service was inactive, the file is applied but
  **NOT verified** at activation. Re-run the verify block after
  the next start: it judges the then-current state. If `keyd` is
  then active, it verifies the current invocation regardless of
  `was_active`; if it is still inactive, exit 0 is a renewed
  deferral, **not** a pass — do not test chords yet, and re-run
  the block again after a later start; if `was_active` was
  `active` but `keyd` is now inactive, the block fails and you
  roll back; if the current state is `failed` or anything else
  unexpected, the block fails as well (not a deferral) — only
  after a pass do you test the chords, and the first checks after
  the next start are the verify block below, then the chords. On keyd < 2.6 an inactive service also
  cannot be post-activation-tested without starting it, so the
  fallback block below STOPs before the move in that case: validate
  the candidate with a >= 2.6 binary and use the >= 2.6 path, or
  make a separate deliberate temporary-start decision by hand;
  never leave an unvalidated config to load at the next start/boot.
* **Fresh shell: run the recovery block first.** In the same shell
  that took the snapshot and ran the setup block below, skip this
  block. In a new shell, run this block first and re-enter the
  EDIT values (the snapshot path printed in step 3, and the
  `was_enabled`/`was_active` values recorded in step 1). Quote an
  assignment if its path contains spaces.

  ```bash
  snap=/etc/keyd.bak.XXXXXXXX   # EDIT: the new snapshot path printed in step 3
  if ! [ -d "$snap" ] || ! sudo test -e "$snap/changed.list"; then
    echo "changed.list missing in $snap; STOP" >&2; exit 1
  fi
  mapfile -t changed < <(sudo cat "$snap/changed.list")
  [ "${#changed[@]}" -eq 1 ] \
    || { echo "changed.list must contain exactly one line (the owner); STOP" >&2; exit 1; }
  owner="${changed[0]}"
  candidate="$owner.staged"
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner from changed.list is outside /etc/keyd; STOP" >&2; exit 1 ;;
  esac
  # was_enabled/was_active are not persisted: re-enter the step 1 values, e.g.
  # was_enabled=enabled; was_active=active   (EDIT to the recorded values)
  : "${was_enabled:?re-enter was_enabled from step 1}"
  : "${was_active:?re-enter was_active from step 1}"
  ```

* **Stage only the owner.** Set `owner` to the sole owner identified
  above (the same value as in the scope check; quote the assignment
  if the path contains spaces), reuse `snap` from step 3 and the
  `was_enabled`/`was_active` recorded in step 1 (do NOT re-record
  them now). Any pre-existing `*.staged` file — including a stale
  `chell.conf.staged` — STOPs this block before anything is staged;
  inspect it and move it away yourself (nothing here deletes or
  promotes it). The exact target list is persisted as the sole line
  of `changed.list` in the new snapshot, so a fresh shell can
  recover it with the recovery block above.

  ```bash
  owner=/etc/keyd/default.conf   # EDIT: the one file the current invocation matched for 0001:0001 (step 6)
  candidate="$owner.staged"
  changed=( "$owner" )
  snap=/etc/keyd.bak.XXXXXXXX   # EDIT: reuse the new snapshot path from step 3 (same shell)
  # Reuse was_enabled/was_active recorded in step 1; do NOT re-record them now.
  : "${was_enabled:?record it in step 1}"
  : "${was_active:?record it in step 1}"
  case "$was_enabled" in
    enabled|disabled) ;;
    *) echo "unexpected was_enabled '$was_enabled'; STOP" >&2; exit 1 ;;
  esac
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner is outside /etc/keyd: the snapshot and rollback below do not cover it; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    */../*|*/..|*.staged) echo "owner $owner is not a plain live config path; STOP" >&2; exit 1 ;;
  esac
  [ ! -L "$owner" ] || { echo "owner $owner is a symlink; STOP: the snapshot and rollback do not cover its target" >&2; exit 1; }
  if ! [ -d "$snap" ] || ! sudo test -e "$snap/.complete"; then
    echo "new snapshot missing or incomplete: $snap; STOP (step 3)" >&2; exit 1
  fi
  # Reject every pre-existing staged file BEFORE creating ours: any *.staged
  # file present now is stale or another attempt (incl. chell.conf.staged).
  # Inspect it and move it away yourself; nothing here deletes or promotes it.
  for s in /etc/keyd/*.staged; do
    [ -e "$s" ] || continue
    echo "stale staged file present: $s; inspect/move it away first; STOP" >&2; exit 1
  done
  for s in "$(dirname "$candidate")"/*.staged; do
    [ -e "$s" ] || continue
    echo "stale staged file present: $s; inspect/move it away first; STOP" >&2; exit 1
  done
  [ -e "$owner" ] || { echo "owner missing: $owner; STOP" >&2; exit 1; }
  [ ! -e "$candidate" ] || { echo "$candidate exists; move it away first; STOP" >&2; exit 1; }
  # Persist the exact target list: one element, one line, so a fresh shell
  # can recover it via the recovery block above (changed.list: sole line).
  printf '%s\n' "${changed[@]}" | sudo tee "$snap/changed.list" >/dev/null \
    || { echo "could not persist $snap/changed.list; STOP" >&2; exit 1; }
  sudo cp -a "$owner" "$candidate" || { echo "staging $owner failed; nothing live changed" >&2; exit 1; }
  # Stage only: do not edit yet. Inspect "$candidate" with the next
  # block first, then edit the staged copy by the branch it shows.
  ```

* **Inspect the staged copy before editing it.** Run the next block
  on `$candidate` only (the staged copy above, never the live
  `$owner`). The `|| true` suffixes are deliberate: a grep with no
  match is positive evidence for the absent-pair branch, and it
  must not abort a root shell. Read the outputs together, keeping
  their two jobs separate: the first grep is discovery only — it
  lists the relevant section headers and every `backspace =` line,
  including commented lines, so a commented template pair is
  discoverable there with its `#` visible; commented lines are
  inert (a commented header belongs to no active section, and a
  commented binding never counts as an active binding). The awk is
  active attribution only: it tracks only active headers and
  active `backspace` bindings (skipping comment lines), and is
  authoritative only for effective active section membership and
  active binding counts. The `[alt` grep lists active
  `[alt...` headers (a `[altgr:...]` line there is AltGr, not an
  `[alt:...]` section). Count active headers by their exact name
  before any `:` (`alt`, `meta` and `altgr` separately): a bare
  `[alt]`, `[meta]` or `[altgr]` is the same layer as its suffixed
  forms, because keyd identifies a layer by the name before the
  `:` — so a later `backspace =` line for that layer silently
  overrides an earlier one. The `[alt` grep also catches `altgr`
  and any custom `alt*` names, so eyeball the full header text
  rather than trusting that prefix; likewise judge the
  `[meta`/`[altgr` grep by the full header. Commented headers are
  inert and never count as an existing layer.

  ```bash
  sudo grep -nE '^[[:space:]]*#?[[:space:]]*\[(alt[^]]*|meta[^]]*|global)\]|^[[:space:]]*#?[[:space:]]*backspace[[:space:]]*=' "$candidate" || true
  sudo awk '/^[[:space:]]*#/ {next} /^[[:space:]]*\[/ {sec=$0} /^[[:space:]]*backspace[[:space:]]*=/ {print FNR ": " sec " => " $0}' "$candidate" || true
  sudo grep -nE '^[[:space:]]*\[alt' "$candidate" || true
  sudo grep -nE '^[[:space:]]*\[(meta|altgr)' "$candidate" || true
  ```

* **Edit the staged copy only, by branch:** run
  `sudoedit "$candidate"`. Apply the Search Delete bullet below
  only if you are adding Search+Backspace in this update (and
  follow its shape/STOP cases); apply exactly one Left Alt branch
  below only if you are enabling Left Alt in this update — the one
  matching the staged shape (if it matches more than one, follow
  the STOP/cross-reference in those bullets). If you are not
  enabling Left Alt, make no Alt edit (the Alt STOP branches do
  not apply, but the Search/meta and scope/include gates still
  do). If you are reverting Left Alt instead of enabling it, do
  not use the forward branches — use the opt-in revert branches
  below (revert bullet). Do not copy the repo `cros.conf` over
  the staged file. In what follows, an **alt-equivalent** header
  is an active (uncommented) header whose name before any `:`
  is exactly `alt` — bare or with any suffix; likewise
  **meta-equivalent** and **altgr-equivalent** for `meta` /
  `altgr`. An **exact-form** header is the whole header `[alt]`
  or `[alt:A]` (resp. `[meta]` or `[meta:M]`; `[altgr]` or
  `[altgr:G]` for AltGr), with whitespace allowed only around
  it. Commented headers never count as an existing layer.
  Apply the Left Alt sub-branches in order; the first match
  wins.

  * **Search Delete (meta-equivalent):** if there are at least
    two active meta-equivalent headers, or a single active
    meta-equivalent header that is not exact-form, STOP for a
    deliberate merge. If there is exactly one meta-equivalent
    header and it is exact-form (`[meta]` or `[meta:M]`): if it
    has more than one active `backspace` binding, STOP for a
    deliberate merge — keyd takes the last binding, so neither
    doing nothing nor adding one is intent-safe. If it
    has no active `backspace` binding (active-attribution awk
    above; commented lines are not bindings), add exactly
    `backspace = delete` inside that section, after its last
    binding — a bare `[meta]` stays bare, with no new header. If
    its active binding is `backspace = delete`, do nothing for
    Search Delete. If its active binding is another value, STOP
    for a deliberate merge — do not silently overwrite it. If
    there is no active meta-equivalent section at all, STOP for
    deliberate placement — do not create a meta section in this
    branch.
  * **Alt binding in an included file:** if the owner includes
    another file and the Alt binding lives there, STOP for a
    deliberate merge — do not silently edit that second file under
    this owner-only branch (consistent with the include rule above).
  * **STOP multiple/ambiguous Alt:** STOP for a deliberate merge
    if there are at least two active alt-equivalent headers in
    any form (a bare `[alt]` plus a suffixed one counts as
    multiple), or a single active alt-equivalent header that is
    not exact-form (for example `[alt:B]`, `[alt:AB]` or
    `[alt:A-C]`), or an alt-looking case-variant header (for
    example `[Alt]`) that carries an active `backspace` binding. Keyd
    merges repeated headings for the same layer and the later
    `backspace` binding wins by position, so which section
    would be effective is an operator decision: do not pick a
    section, and do not add or uncomment another Alt section
    to override an existing one.
  * **Existing single Alt layer:** if there is exactly one
    active alt-equivalent header and it is exact-form (`[alt]`
    or `[alt:A]`), this branch wins over the pair branches
    below even if a commented pair or fragment is also present
    (leave any such commented lines untouched). If that section
    has more than one active `backspace` binding, STOP for a
    deliberate merge — keyd takes the last binding, so neither
    doing nothing nor adding one is intent-safe. If that section
    has no active `backspace` binding (active-attribution awk
    above; commented lines are not bindings), add only
    `backspace = delete` inside it, at the end of the section,
    with no second header — a bare `[alt]` stays bare —
    preserving all other bindings. If its active binding is
    `backspace = delete`, do nothing. If its active binding is
    `backspace = <other>`, STOP for a deliberate merge — do not
    overwrite that binding in this update.
  * **Pair present:** alt-equivalent count is 0 and a consecutive
    commented `# [alt:A]` is immediately followed by
    `# backspace = delete` (shown by the first grep, with line
    numbers and the `#` visible; the active-attribution awk does
    not list commented lines): uncomment exactly those two lines.
    An altgr-equivalent section (`[altgr]` bare or `[altgr:G]`,
    in any count) does not block this branch: preserve it
    verbatim. Right Alt/AltGr stays unchanged.
  * **Partial/drifted pair:** alt-equivalent count is 0 and
    recognisable pair fragments are present (only the header or
    only the binding is commented, or the pair is non-adjacent
    or spacing-drifted, for example `#backspace=delete`):
    normalize only commented (`#`) fragment lines. STOP for a
    deliberate merge instead if normalization would delete, move,
    uncomment or re-section any active line; or if the
    active-attribution awk prints an active `backspace` binding
    with an empty section (`:  =>`, before the first active
    header — its layer cannot be established, and keyd rejects
    such a file); or if an active `backspace` binding follows a
    commented `# [alt:A]` fragment with no intervening active
    header (the awk may attribute it to a preceding `[main]` or
    `[meta:M]`, but whether it is a fragment or that section's
    binding is an operator decision). Untouched active bindings
    in other sections (for example the `[meta:M]` Search binding
    above a commented header fragment) are not fragments and do
    not block normalization. Normalize the staged copy to exactly
    `[alt:A]` followed by
    `backspace = delete` — adjacent, single spaces around `=`,
    in their own section after the meta-equivalent section and
    before `[global]` (if there is no `[global]`, immediately
    after the last meta-equivalent binding; if there is no
    meta-equivalent section, immediately before `[global]`; if
    neither anchor exists, STOP for deliberate placement) — and
    remove any stranded duplicate lines so exactly one pair
    remains. (If the alt-equivalent count is at least 1, the
    existing-layer or STOP branches above have already decided
    this shape.)
  * **Pair absent (including only-AltGr):** alt-equivalent
    count is 0 and no pair fragments are present (pre-PR
    shape): insert exactly `[alt:A]` then
    `backspace = delete` as a new section immediately after
    the last meta-equivalent binding and before `[global]`
    (mirror the shipped layout; if there is no `[global]`,
    after that last meta-equivalent binding; if there is no
    meta-equivalent section, immediately before `[global]`; if
    neither anchor exists, STOP for deliberate placement). An
    altgr-equivalent section alone (`[altgr]` bare or
    `[altgr:G]`) is not an alt-equivalent section: preserve it
    verbatim, and never add a Left Alt binding inside it.
    Never add a bare `backspace = delete` inside a
    meta-equivalent section for Left Alt — that would become a
    second Search chord.
* **keyd >= 2.6: validate only the candidate.** `keyd check` is
  syntax-only and cannot detect duplicate or equal-rank ids (step
  2), so the verify block below is still required. Every include
  target in the candidate is checked for existence first (relative
  to the candidate's directory, or the share dirs); the
  include-content gate above still applies. Activate only after
  this block passes. In a fresh shell, run the recovery block
  first.

  ```bash
  # keyd >= 2.6 only. Fresh shell: run the recovery block first.
  : "${owner:?set owner in setup}"
  candidate="$owner.staged"
  [ -e "$candidate" ] || { echo "candidate missing: $candidate; STOP" >&2; exit 1; }
  dir=$(dirname "$candidate")
  while read -r inc; do
    [ -n "$inc" ] || continue
    case "$inc" in
      /*) sudo test -e "$inc" || { echo "unresolved include '$inc' in $candidate; STOP" >&2; exit 1; } ;;
      *) if ! sudo test -e "$dir/$inc" \
          && ! sudo test -e "/usr/share/keyd/$inc" \
          && ! sudo test -e "/usr/local/share/keyd/$inc"; then
           echo "unresolved include '$inc' in $candidate; STOP" >&2; exit 1
         fi ;;
    esac
  done < <(sudo awk '$1 == "include" { print $2 }' "$candidate")
  check_keyd() {
    if command -v keyd.rvaiya >/dev/null; then keyd.rvaiya check "$1"
    elif command -v keyd >/dev/null; then keyd check "$1"
    else echo "keyd not found" >&2; return 1
    fi
  }
  check_keyd "$candidate" || { echo "check failed for $candidate; nothing live changed" >&2; exit 1; }
  ```

* **keyd >= 2.6: activate only the candidate.** One checked move
  of `$candidate` onto `$owner`, and a restart only if
  `was_active` is `active` (never an enable). If any other
  `*.staged` file has appeared since setup, this block STOPs
  before the move. On any failure, roll back with the owner-only
  rollback below. In a fresh shell, run the recovery block first.

  ```bash
  # keyd >= 2.6 only, after the validate block. Fresh shell: recovery first.
  : "${owner:?set owner in setup}"
  : "${was_enabled:?record it in step 1}"
  : "${was_active:?record it in step 1}"
  case "$was_enabled" in
    enabled|disabled) ;;
    *) echo "unexpected was_enabled '$was_enabled'; STOP" >&2; exit 1 ;;
  esac
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner is outside /etc/keyd; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    */../*|*/..|*.staged) echo "owner $owner is not a plain live config path; STOP" >&2; exit 1 ;;
  esac
  [ ! -L "$owner" ] || { echo "owner $owner is a symlink; STOP" >&2; exit 1; }
  now_active=$(systemctl is-active keyd 2>/dev/null || true)
  [ "$now_active" = "$was_active" ] || { echo "was_active is stale (now: $now_active); STOP, re-record step 1 before activating" >&2; exit 1; }
  candidate="$owner.staged"
  [ -e "$candidate" ] || { echo "candidate missing: $candidate; STOP" >&2; exit 1; }
  found=()
  for d in /etc/keyd "$(dirname "$candidate")"; do
    for s in "$d"/*.staged; do
      [ -e "$s" ] || continue
      dup=
      for f in ${found[@]+"${found[@]}"}; do
        [ "$f" = "$s" ] && dup=1
      done
      [ -n "$dup" ] || found+=( "$s" )
    done
  done
  if [ "${#found[@]}" -ne 1 ] || [ "${found[0]}" != "$candidate" ]; then
    echo "staged files are not exactly $candidate; inspect every *.staged file; STOP" >&2; exit 1
  fi
  sudo mv "$candidate" "$owner" || { echo "activation move failed; roll back (owner-only rollback below)" >&2; exit 1; }
  if [ "$was_active" = active ]; then
    sudo systemctl restart keyd || { echo "restart failed; roll back (owner-only rollback below)" >&2; exit 1; }
  else
    echo "was_active is inactive: keyd not started or enabled here; file applied but NOT verified (see verify block)"
  fi
  ```

* **keyd < 2.6: fallback (no pre-activation check).** On keyd < 2.6
  (for example Ubuntu 26.04 / 2.5.0, where `check` prints usage
  and exits 0 without validating anything) the config is live
  before you can find out whether it parses: this is an
  UNAVOIDABLE post-activation fallback, unlike keyd >= 2.6. Keep
  a second TTY/root shell open and the new snapshot in hand. If
  `was_active` is not `active`, the block below STOPs before the
  move (see the service-preservation bullet above). For the
  active case there is one checked move, a restart, and a dump of
  the current invocation: inspect that dump, and on any error STOP
  and roll back immediately with the owner-only rollback below;
  if it is clean, run the verify block next. In a fresh shell,
  run the recovery block first.

  ```bash
  # keyd < 2.6 fallback only. Fresh shell: recovery first. Keep a second TTY open.
  : "${owner:?set owner in setup}"
  : "${was_enabled:?record it in step 1}"
  : "${was_active:?record it in step 1}"
  case "$was_enabled" in
    enabled|disabled) ;;
    *) echo "unexpected was_enabled '$was_enabled'; STOP" >&2; exit 1 ;;
  esac
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP" >&2; exit 1 ;;
  esac
  if [ "$was_active" != active ]; then
    echo "keyd < 2.6 with was_active=$was_active: STOP before moving $owner.staged; an inactive service cannot be post-activation-tested without starting it. Validate the candidate with a >= 2.6 binary and use the >= 2.6 path, or make a separate deliberate temporary-start decision; do not leave an unvalidated config to load at the next start or boot" >&2; exit 1
  fi
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner is outside /etc/keyd; STOP" >&2; exit 1 ;;
  esac
  case "$owner" in
    */../*|*/..|*.staged) echo "owner $owner is not a plain live config path; STOP" >&2; exit 1 ;;
  esac
  [ ! -L "$owner" ] || { echo "owner $owner is a symlink; STOP" >&2; exit 1; }
  now_active=$(systemctl is-active keyd 2>/dev/null || true)
  [ "$now_active" = "$was_active" ] || { echo "was_active is stale (now: $now_active); STOP, re-record step 1 before activating" >&2; exit 1; }
  candidate="$owner.staged"
  [ -e "$candidate" ] || { echo "candidate missing: $candidate; STOP" >&2; exit 1; }
  found=()
  for d in /etc/keyd "$(dirname "$candidate")"; do
    for s in "$d"/*.staged; do
      [ -e "$s" ] || continue
      dup=
      for f in ${found[@]+"${found[@]}"}; do
        [ "$f" = "$s" ] && dup=1
      done
      [ -n "$dup" ] || found+=( "$s" )
    done
  done
  if [ "${#found[@]}" -ne 1 ] || [ "${found[0]}" != "$candidate" ]; then
    echo "staged files are not exactly $candidate; inspect every *.staged file; STOP" >&2; exit 1
  fi
  sudo mv "$candidate" "$owner" || { echo "activation move failed; roll back (owner-only rollback below)" >&2; exit 1; }
  sudo systemctl restart keyd || { echo "restart failed; roll back (owner-only rollback below)" >&2; exit 1; }
  journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"
  ```

* **Verify the same owner in the current invocation.** Run this
  after a >= 2.6 activation, after a clean < 2.6 fallback dump,
  or, in the deferred case, at the next start (re-run it then;
  repeat after a later start for as long as it defers). The block
  first validates `was_active` (`active`|`inactive`, anything else
  STOPs), then reads the current state separately as
  `now_active=$(systemctl is-active keyd ...)`. `was_active` (and
  `was_enabled`) stay immutable historical rollback state — never
  overwrite them to force a result. Unlike the activation
  blocks' pre-move stale check, which requires `now_active` to
  equal `was_active` *before* the move, this block does **not**
  require that equality: it judges the then-current state, so an
  initially inactive service is verified once it is active.
  Cases: now `active` (whatever `was_active` was) verifies the
  current invocation; now `inactive` with `was_active=inactive`
  prints NOT verified (deferred) and exits 0 — **not** a pass, do
  not test chords yet; now `inactive` with `was_active=active`
  fails (exit 1, roll back); any other current state (`failed`,
  `activating`, `deactivating`, empty, unknown) fails as well —
  that is not a deferral: investigate, re-run this block if the
  state becomes active, otherwise roll back. When verifying,
  eyeball the printed `DEVICE` lines: the match must be for the
  internal AT keyboard (`0001:0001`, AT Translated Set 2
  keyboard) and must name `$owner` (exactly one such match line;
  the bounded grep below is necessary, not sufficient), with no
  `error`/`failed` lines in the current invocation. On any
  mismatch or error, roll back with the owner-only rollback
  below. Only after a pass, test Search+Backspace, Left
  Alt+Backspace (if enabled) and plain Backspace — and, after a
  deliberate revert re-verified this way, also test passthrough
  of the reverted chord. In a fresh shell, run the recovery
  block first and re-enter `was_active` unchanged, as recorded
  in step 1.

  ```bash
  # Fresh shell: recovery first (sets owner). Re-enter was_active unchanged; never overwrite it.
  : "${owner:?set owner in setup or the recovery block}"
  : "${was_active:?record it in step 1}"
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP" >&2; exit 1 ;;
  esac
  now_active=$(systemctl is-active keyd 2>/dev/null || true)
  case "$now_active" in
    active)
      inv=$(systemctl show -p InvocationID --value keyd 2>/dev/null || true)
      if [ -z "$inv" ] || [ "$inv" = "(null)" ]; then
        echo "keyd is active but has no current invocation id ('$inv'); STOP, roll back (owner-only rollback below)" >&2; exit 1
      fi
      journal=$(journalctl -b _SYSTEMD_INVOCATION_ID="$inv" 2>/dev/null) || { echo "journalctl failed for current invocation $inv; STOP, roll back (owner-only rollback below)" >&2; exit 1; }
      printf '%s\n' "$journal" | grep -iE 'DEVICE: (match|ignoring)|error|failed' || true
      if printf '%s\n' "$journal" | grep -qiE 'error|failed'; then
        echo "error or failed line(s) in the current invocation (see above); STOP, roll back (owner-only rollback below)" >&2; exit 1
      fi
      match_lines=$(printf '%s\n' "$journal" | grep -F "match" | grep -F "0001:0001" | grep -F -e " $owner " -e " $owner"$'\t' || true)
      match_count=$(printf '%s\n' "$match_lines" | grep -c . || true)
      if [ "$match_count" -ne 1 ]; then
        echo "expected exactly one current-invocation match line for 0001:0001 naming $owner, found $match_count; STOP, roll back (owner-only rollback below)" >&2; exit 1
      fi
      printf '%s\n' "$match_lines"
      echo "verified: the current invocation matched $owner for 0001:0001, with no error or failed lines"
      ;;
    inactive)
      if [ "$was_active" = inactive ]; then
        echo "NOT verified (deferred): was_active is inactive and keyd is still inactive, so this file is applied but has no current invocation to check; do not test chords yet; re-run this block after the next start"
      else
        echo "FAIL: was_active was active but keyd is now inactive; STOP, roll back (owner-only rollback below)" >&2; exit 1
      fi
      ;;
    *)
      echo "FAIL: unexpected current keyd state '$now_active' (was_active=$was_active); this is not a deferral; STOP, investigate the service state, re-run this verify block if it becomes active, otherwise roll back (owner-only rollback below)" >&2; exit 1
      ;;
  esac
  ```

* **To revert (opt-in revert, not error rollback):** use the same
  workflow on a staged copy — stage only the owner, edit the staged
  copy by the branch below, then validate, activate and re-verify
  per the blocks above, rolling back (owner-only rollback below) on
  any error. This deliberate, re-validated revert is different from
  the error rollback below, which restores the snapshot's exact
  bytes on any error. Apply only the revert sub-branch for what
  you are reverting in this update: a Search-only revert makes no
  Alt edit (the Alt revert branches do not apply), and an Alt-only
  revert makes no `[meta:M]` edit (the Inserted Search line branch
  does not apply). Revert only the specific mapping this update
  added or normalized, by branch:

  * **Re-inspect first:** re-run the inspection block above on
    the staged copy — the first grep for commented-pair
    discovery, the active-attribution awk only for active
    membership/counts — and count active alt-/meta-/
    altgr-equivalent headers by exact name before `:`. Apply
    exactly the one sub-branch below matching the shape this
    update created. If you are reverting Alt and the Alt shape
    is multiple, ambiguous or mixed — for example a bare
    `[alt]` section together with an uncommented pair that the
    forward procedure would not have produced — STOP for a
    deliberate merge and make no Alt revert edit here; this
    Alt-shape STOP applies when reverting Alt, while a
    Search-only revert is governed by the Search/meta shape
    only.
  * **Uncommented shipped pair:** re-comment exactly both lines
    (`# [alt:A]` and `# backspace = delete`). This branch
    applies only to the pair-present shape: no alt-equivalent
    section pre-existed this update.
  * **Newly inserted `[alt:A]` section:** remove exactly the
    inserted header and binding lines. (This also covers a
    section inserted while only an altgr-equivalent section
    pre-existed — `[altgr]` bare or `[altgr:G]`: preserve that
    section verbatim.)
  * **Binding merged into a pre-existing alt-equivalent
    section:** remove only the added `backspace = delete` line
    from the pre-existing alt-equivalent section (`[alt:A]` or
    bare `[alt]`); the header and all pre-existing bindings
    stay, and a bare `[alt]` header stays bare (never rename,
    delete or re-comment it). Any commented pair or fragments
    that the forward existing-layer branch left inert stay
    untouched.
  * **Normalized partial/drifted pair:** revert only what this
    update added or normalized, by its original shape. Forward
    normalization ran only when the alt-equivalent count was 0;
    if this revert inspection (against the snapshot) shows a
    pre-existing active alt-equivalent header, STOP under the
    re-inspect guard above instead:
    * drifted commented pair (both lines commented, spacing-drifted
      or non-adjacent): re-comment the normalized pair;
    * header-only commented (`# [alt:A]`, binding added by
      normalize): remove the added binding line and re-comment
      the header only (back to the original);
    * binding-only commented (header inserted by normalize):
      remove the inserted header and binding lines — the original
      stranded commented binding is not restored byte-for-byte;
    * active header with commented binding: not a normalize
      shape (forward normalization ran only at alt-equivalent
      count 0) — see the merged-binding branch above instead.
  * **Inserted Search line:** if this update inserted
    `backspace = delete` into a single exact-form
    meta-equivalent section (`[meta:M]` or bare `[meta]`),
    remove only that line; the header is unchanged (a bare
    `[meta]` stays bare).
  * **Pre-existing binding that caused a STOP:** never delete it.
    (A STOP branch made no edit here; handle it as a deliberate
    merge outside this update.)
* **On any error: roll back only the owner.** Run this promptly on
  any activation, restart, parse or verify failure: it restores
  only `$owner` from the new snapshot, removes only
  `$owner.staged`, and restores the service state recorded in
  step 1 (an `enable` here only restores a previously enabled
  service; until the restart inside the service case, the old
  in-memory config is still running if `was_active` was `active`).
  The recorded `was_*` values are immutable historical state for
  this rollback; the verify block above reads the current service
  state separately (`now_active`) and never rewrites them. In a
  fresh shell, run the recovery block first.

  ```bash
  # Fresh shell: run the recovery block first (it sets owner and snap).
  : "${snap:?set snap from step 3}"
  : "${owner:?set owner in setup or the recovery block}"
  : "${was_enabled:?record it in step 1}"
  : "${was_active:?record it in step 1}"
  case "$was_enabled" in
    enabled|disabled) ;;
    *) echo "unexpected was_enabled '$was_enabled'; STOP, restore nothing here" >&2; exit 1 ;;
  esac
  case "$was_active" in
    active|inactive) ;;
    *) echo "unexpected was_active '$was_active'; STOP, restore nothing here" >&2; exit 1 ;;
  esac
  if ! [ -d "$snap" ] || ! sudo test -e "$snap/.complete"; then
    echo "snapshot missing or incomplete: $snap; STOP, restore/delete nothing" >&2; exit 1
  fi
  case "$owner" in
    /etc/keyd/*) ;;
    *) echo "owner $owner is outside /etc/keyd; STOP, restore nothing" >&2; exit 1 ;;
  esac
  case "$owner" in
    */../*|*/..|*.staged) echo "owner $owner is not a plain live config path; STOP, restore nothing" >&2; exit 1 ;;
  esac
  [ ! -L "$owner" ] || { echo "owner $owner is a symlink; STOP, restore nothing" >&2; exit 1; }
  rel=${owner#/etc/keyd/}
  sudo test -e "$snap/$rel" || { echo "snapshot does not contain $rel ($snap/$rel); STOP, restore/delete nothing" >&2; exit 1; }
  candidate="$owner.staged"
  sudo cp -a "$snap/$rel" "$owner" || { echo "restore of $owner failed; STOP" >&2; exit 1; }
  sudo rm -f "$candidate" || { echo "removing $candidate failed; STOP" >&2; exit 1; }
  case "${was_enabled}-${was_active}" in
    enabled-active) sudo systemctl enable keyd || exit 1; sudo systemctl restart keyd || exit 1 ;;
    enabled-inactive) sudo systemctl enable keyd || exit 1; sudo systemctl stop keyd || exit 1 ;;
    disabled-active) sudo systemctl disable keyd || exit 1; sudo systemctl restart keyd || exit 1 ;;
    disabled-inactive) sudo systemctl stop keyd || exit 1; sudo systemctl disable keyd || exit 1 ;;
    *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2; exit 1 ;;
  esac
  ```

  After a rollback that restarted `keyd`, re-run the verify block
  above to confirm the restored owner is the current match.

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
