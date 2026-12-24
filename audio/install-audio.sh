#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# audio/install-audio.sh - AVS Audio Enablement for HP Chromebook 13 G1 (Chell)
# Fixes: UCM fallback symlinks, PCM index, mixer unmute, WirePlumber priority & suspend
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"
# shellcheck source=lib/distro.sh
source "$ROOT_DIR/lib/distro.sh"
# shellcheck source=lib/backup.sh
source "$ROOT_DIR/lib/backup.sh"
# MANIFEST_FILE and BACKUP_BASE_DIR are defined by lib/backup.sh.
# shellcheck disable=SC2154
# shellcheck source=lib/syscheck.sh
# Tolerant source: --help/--check must keep working in incomplete checkouts
# missing lib/syscheck.sh. The install path still fails closed via the
# type -t guard in install_audio (#42).
source "$ROOT_DIR/lib/syscheck.sh" 2> /dev/null || true

UCM_DST="/usr/share/alsa/ucm2"
# WP_DST derives from the shared suspend-config target so its default
# cannot drift from power's. Legacy compat: tests/callers may override
# WP_DST after sourcing; the --check listing and the AVS deploy always
# follow the current WP_DST, and deploy_wireplumber deploys the suspend
# config under an overridden WP_DST too (see _WP_DST_AT_SOURCE below).
# An unmodified WP_DST deploys the suspend config to the shared target.
WP_DST="$(dirname "$CHELL_SHARED_WP_SUSPEND_TARGET")"
_WP_DST_AT_SOURCE="$WP_DST"
WP_SRC_DISABLE="$ROOT_DIR/power/wireplumber/50-disable-suspend.conf"
WP_SRC_AVS="$SCRIPT_DIR/wireplumber/50-avs-chell.conf"

# Kernel module parameter that selects the pre-6.16 AVS card names/PCM
# numbering. It exists only on kernels carrying the AVS board-name rework.
# Both variables can be pointed at fixtures by the hermetic tests.
AVS_OBSOLETE_PARAM="${CROS_AVS_OBSOLETE_PARAM_FILE:-/sys/module/snd_soc_avs/parameters/obsolete_card_names}"
AVS_KERNEL_RELEASE="${CROS_AVS_KERNEL_RELEASE:-}"
AVS_MODPROBE_DIR="${CROS_AVS_MODPROBE_DIR:-/etc/modprobe.d}"
AVS_CMDLINE_FILE="${CROS_AVS_CMDLINE_FILE:-/proc/cmdline}"

# ALSA persistent mixer state (alsactl store target). Snapshotted before
# alsactl init/store and fix_mixers mutate it (#48) so uninstall can
# restore it (or remove the file alsactl created). Pointed at a fixture
# by the hermetic tests.
ASOUND_STATE="${CROS_ASOUND_STATE_FILE:-/var/lib/alsa/asound.state}"

# ALSA sound-card identity files. Pointed at fixtures by hermetic tests.
# When CROS_ASOUND_CARDS_FILE is explicitly set (non-empty) without
# CROS_ASOUND_SYSFS_DIR, avs_resolve_card_id skips sysfs cross-checking so
# real host /sys/class/sound never leaks into synthetic card-table tests.
ASOUND_CARDS_FILE="${CROS_ASOUND_CARDS_FILE:-/proc/asound/cards}"
if [ -n "${CROS_ASOUND_SYSFS_DIR:-}" ]; then
    ASOUND_SYSFS_DIR="$CROS_ASOUND_SYSFS_DIR"
elif [ -n "${CROS_ASOUND_SYSFS_DIR+x}" ]; then
    ASOUND_SYSFS_DIR=""
elif [ -n "${CROS_ASOUND_CARDS_FILE:-}" ]; then
    ASOUND_SYSFS_DIR=""
else
    ASOUND_SYSFS_DIR="/sys/class/sound"
fi

alsa_live_snapshot_path() {
    # Independent snapshot of the LIVE mixer controls captured with
    # `alsactl -f <this path> store` before install mutates them: the
    # persisted $ASOUND_STATE may be stale (yesterday's saved controls
    # vs unsaved live tweaks), so uninstall prefers this file when
    # reapplying (#48). Best-effort: absent/empty means unavailable and
    # uninstall falls back to the persisted-file snapshot.
    printf '%s/alsa-live-preinstall.state' "$BACKUP_BASE_DIR"
}

alsa_reapply_pending_path() {
    # Marker that an ALSA live reapply is still owed (rollback restored
    # the pre-install state but alsactl has not successfully reapplied
    # it yet — e.g. a sibling record failed this uninstall). Written at
    # uninstall start, removed only after a successful alsactl restore,
    # so retries retain the exact source even after manifest release.
    printf '%s/alsa-reapply-pending' "$BACKUP_BASE_DIR"
}

alsa_live_capture_unavailable_path() {
    # Sentinel recording that THIS install cycle's original live ALSA
    # capture failed (or was refused because a cycle is already in
    # progress). Its presence suppresses recapture:
    # without it, a later reinstall would recapture the already
    # install-mutated live controls and uninstall would prefer that
    # mutated state over the persisted pre-install baseline. While
    # the sentinel exists, uninstall never prefers a live snapshot
    # (even a bogus/promoted one) and falls back to the persisted
    # baseline. Its lifetime is one install cycle, exactly like the
    # live snapshot: cleared when the cycle ends (successful
    # reapply, removed=false suppression, or stale-leftover removal
    # at the next fresh install).
    printf '%s/alsa-live-capture-unavailable' "$BACKUP_BASE_DIR"
}

# Base for per-user runtime dirs ($CROS_RUNTIME_DIR_BASE/<uid>), normally
# /run/user. Trusted-env test seam only: production default is /run/user.
CROS_RUNTIME_DIR_BASE="${CROS_RUNTIME_DIR_BASE:-/run/user}"

# UCM files that may carry the front-end PCM index for the Chell AVS cards.
# Printed as a function so tests can override UCM_DST after sourcing.
ucm_pcm_files() {
    printf '%s\n' \
        "$UCM_DST/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf" \
        "$UCM_DST/Intel/avs/avs_nau8825/avs_nau8825-HiFi.conf" \
        "$UCM_DST/Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0-HiFi.conf" \
        "$UCM_DST/Intel/avs/avs_dmic/DMIC-2ch-HiFi.conf" \
        "$UCM_DST/Intel/avs/avs_dmic/DMIC-4ch-HiFi.conf"
}

# SSM4567 BootSequence file carrying the Left/Right Master Playback
# Volume csets. Kept out of ucm_pcm_files() (it has no PCM index);
# printed as a function so tests can override UCM_DST after sourcing.
ucm_ssm4567_bootsequence_file() {
    printf '%s\n' "$UCM_DST/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf"
}

# Legacy templates ship hw:${CardId},1 (SSM4567/NAU8825 playback and NAU8825
# capture) and hw:${CardId},2 (DMIC capture). The right boundary keeps
# multi-digit indices (,10/,12/,20) from matching.
UCM_STALE_INDEX_RE='hw:\$\{CardId\},[12]([^0-9]|$)'
UCM_ZERO_INDEX_RE='hw:\$\{CardId\},0([^0-9]|$)'

# Shared strict parser/classifier/transformer for top-level ALSA UCM2
# BootSequence [ ... ] blocks. Runs under `python3 -I` on raw bytes decoded
# with latin-1 so byte offsets stay 1:1, arbitrary non-UTF-8 comment bytes
# survive verbatim, and locale (LC_ALL) cannot affect parsing.
# Note: line-spliced target values (\\\n / \\\r\n) are normalized when probing
# keywords/names and rejected inside quoted cset payloads in top-level
# BootSequence; ALSA native `<...>` include directives are rejected everywhere
# outside `#` comments and quoted strings; numid= targeting and `Include`
# directive blocks (outside BootSequence) are out of scope (cannot resolve
# statically); symlinked ancestor directories
# are allowed (O_NOFOLLOW applies to leaf files only); and atomic replacement
# via mv -fT does not preserve source xattrs, ACLs, or hardlinks.
read -r -d '' _SSM4567_BOOTSEQUENCE_PY << 'PYEOF' || true
import errno
import hashlib
import os
import re
import stat
import sys

SIDE_NAME = r"(Left|Right) Master Playback Volume"
TARGET_SIDES = ("Left", "Right")
TARGET_NAMES = ("Left Master Playback Volume", "Right Master Playback Volume")

EXACT_RE = re.compile(r"^name='" + SIDE_NAME + r"'(.*)$", re.DOTALL)
VAL_RE = re.compile(r"^([ \t]+)([^ \t\r\n]+)(.*)$", re.DOTALL)
NAME_FIELD_QUOTED_RE = re.compile(
    r"(?i)(?:^|[,\s'\"])name[ \t]*=[ \t]*(['\"])([^'\"]*)\1"
)
NAME_FIELD_LOOSE_RE = re.compile(
    r"(?i)(?:^|[,\s'\"])name[ \t]*=[ \t]*['\"]?"
    + SIDE_NAME
    + r"(?:['\"]|,|$|[ \t\r\n\f\v])"
)
BARE_NAME_RE = re.compile(
    r"^['\"]?" + SIDE_NAME + r"(?:['\"]|,|$|[ \t\r\n\f\v])"
)
CSET_NEXT_RE = re.compile(
    r"cset(?:-(?:tlv|bin-file))?(?=[ \t\r\n\f\v#\]\"'=;,]|$)"
)
LINE_CONT_RE = re.compile(r"(?<!\\)(?:\\\\)*\\\r?\n")
UNESC_RE = re.compile(
    r"\\\r?\n|\\x([0-9a-fA-F]{2})|\\([0-7]{1,3})|\\(.)", re.DOTALL
)
ESC_WS_MAP = {"n": "\n", "r": "\r", "t": "\t", "f": "\f", "v": "\v"}


def sanitize(s):
    out = []
    for ch in s:
        o = ord(ch)
        if 32 <= o <= 126:
            out.append(ch)
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\t":
            out.append("\\t")
        else:
            out.append(f"\\x{o:02x}")
    return "".join(out)


def read_regular_meta(path):
    try:
        lst = os.lstat(path)
    except FileNotFoundError:
        return "missing", None, None
    except PermissionError:
        return "unreadable", None, None
    except OSError:
        return "error", None, None
    if stat.S_ISLNK(lst.st_mode):
        return "symlink", None, None
    if not stat.S_ISREG(lst.st_mode):
        return "non_regular", None, None
    if lst.st_size == 0:
        return "empty", None, None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return "missing", None, None
    except PermissionError:
        return "unreadable", None, None
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            return "symlink", None, None
        return "error", None, None
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode):
            return "non_regular", None, None
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        data = b"".join(chunks)
    except PermissionError:
        return "unreadable", None, None
    except OSError:
        return "error", None, None
    finally:
        os.close(fd)
    if len(data) == 0:
        return "empty", None, None
    return "readable", data, fst


def read_regular(path):
    state, data, _ = read_regular_meta(path)
    return state, data


def file_fingerprint(fst, data):
    digest = hashlib.sha256(data).hexdigest()
    return f"{fst.st_dev}:{fst.st_ino}:{fst.st_size}:{fst.st_uid}:{fst.st_gid}:{stat.S_IMODE(fst.st_mode)}:{digest}"


def scan_quoted(text, start):
    n = len(text)
    q = text[start]
    i = start + 1
    while i < n:
        ch = text[i]
        if ch == "\\":
            if i + 1 >= n:
                return None, None, -1
            if text[i + 1] == "\r" and i + 2 < n and text[i + 2] == "\n":
                i += 3
            else:
                i += 2
            continue
        if ch == q:
            return text[start + 1 : i], start + 1, i + 1
        i += 1
    return None, None, -1


def _unescape_match(m):
    hex_val = m.group(1)
    if hex_val is not None:
        return chr(int(hex_val, 16))
    oct_val = m.group(2)
    if oct_val is not None:
        code = int(oct_val, 8)
        if code <= 0xFF:
            return chr(code)
        return m.group(0)
    ch = m.group(3)
    if ch is None:
        return ""
    return ESC_WS_MAP.get(ch, ch)


def bad_target_side(raw_text):
    probe = UNESC_RE.sub(_unescape_match, raw_text).lstrip(" \t\r\n\f\v")
    quoted_starts = set()
    for m in NAME_FIELD_QUOTED_RE.finditer(probe):
        quoted_starts.add(m.start())
        name = m.group(2)
        if name in TARGET_NAMES:
            return name.split(" ", 1)[0]
    for m in NAME_FIELD_LOOSE_RE.finditer(probe):
        if m.start() not in quoted_starts:
            return m.group(1)
    m = BARE_NAME_RE.match(probe)
    if m:
        return m.group(1)
    return None


def classify_cset_payload(raw_payload, quote_char, content_start):
    if quote_char == '"':
        m = EXACT_RE.match(raw_payload)
        if m:
            side = m.group(1)
            rest = m.group(2)
            mv = VAL_RE.match(rest)
            if not mv:
                return (
                    "malformed",
                    side,
                    None,
                    None,
                    f"missing or improperly separated {side} value",
                )
            ws, tok, tail = mv.group(1), mv.group(2), mv.group(3)
            val_start = content_start + m.start(2) + len(ws)
            val_end = val_start + len(tok)
            if tail.strip(" \t") != "":
                return (
                    "malformed",
                    side,
                    tok,
                    None,
                    f"unexpected trailing content after {side} value '{sanitize(tok)}'",
                )
            if tok == "255":
                return "stale", side, tok, (val_start, val_end), ""
            if tok == "191":
                return "ok", side, tok, None, ""
            return (
                "malformed",
                side,
                tok,
                None,
                f"unexpected {side} value '{sanitize(tok)}' (expected 255 or 191)",
            )
    side = bad_target_side(raw_payload)
    if side is not None:
        return (
            "malformed",
            side,
            None,
            None,
            f"invalid quoting or spacing for {side} Master Playback Volume",
        )
    return "ignore", None, None, None, ""


def format_sides(sides):
    ordered = [s for s in TARGET_SIDES if s in sides]
    return "/".join(ordered)


def skip_ws_comments(text, i):
    n = len(text)
    while i < n:
        if text[i] in " \t\r\n\f\v":
            i += 1
            continue
        if text[i] == "#":
            while i < n and text[i] not in "\r\n":
                i += 1
            continue
        break
    return i


def skip_ws_comments_eq(text, i):
    i = skip_ws_comments(text, i)
    if i < len(text) and text[i] == "=":
        i = skip_ws_comments(text, i + 1)
    return i


def scan_bracket_block(text, start):
    n = len(text)
    i = start + 1
    depth = 1
    while i < n and depth > 0:
        ch = text[i]
        if ch == "#":
            while i < n and text[i] not in "\r\n":
                i += 1
            continue
        if ch in ('"', "'"):
            _, _, end_i = scan_quoted(text, i)
            if end_i < 0:
                return None, -1
            i = end_i
            continue
        if ch == "<":
            return None, -2
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
        i += 1
    if depth != 0:
        return None, -1
    return text[start + 1 : i - 1], i


def fixed_bs_target_side(body):
    n = len(body)
    i = 0
    while i < n:
        ch = body[i]
        if ch in " \t\r\n\f\v;,=[]":
            i += 1
            continue
        if ch == "#":
            while i < n and body[i] not in "\r\n":
                i += 1
            continue
        if ch in ('"', "'"):
            payload, _, end_i = scan_quoted(body, i)
            if end_i < 0:
                return "Left"
            side = bad_target_side(payload)
            if side is not None:
                return side
            i = end_i
            continue
        start = i
        while i < n and body[i] not in "\r\n#];,[]":
            if body[i] in ('"', "'"):
                payload, _, end_i = scan_quoted(body, i)
                if end_i < 0:
                    return "Left"
                side = bad_target_side(payload)
                if side is not None:
                    return side
                i = end_i
                continue
            i += 1
        side = bad_target_side(body[start:i])
        if side is not None:
            return side
    return None


def parse_bootsequence(data):
    values = {"Left": [], "Right": []}
    if b"\x00" in data:
        return "binary", "", "contains NUL byte", values, []
    text = data.decode("latin-1")
    n = len(text)
    i = 0
    brace_depth = 0
    bracket_depth = 0
    in_bs = False
    seen_bs = False
    expect_key = True
    after_eq = False
    saw_prefix = False
    key_dot_cont = False
    errors = []
    bad_sides = set()
    stale_sides = set()
    spans = []

    def fail_syntax(msg, side=""):
        return "malformed", side, msg, values, []

    while i < n:
        ch = text[i]
        if ch in " \t\f\v":
            i += 1
            continue
        if ch in "\r\n":
            expect_key = True
            after_eq = False
            i += 1
            continue
        if ch in ";,":
            expect_key = True
            after_eq = False
            saw_prefix = False
            key_dot_cont = False
            i += 1
            continue
        if ch == "=":
            after_eq = True
            saw_prefix = False
            key_dot_cont = False
            i += 1
            continue
        if ch == "#":
            while i < n and text[i] not in "\r\n":
                i += 1
            continue
        if ch in ('"', "'"):
            is_key = expect_key or key_dot_cont
            qval, _, end_i = scan_quoted(text, i)
            if end_i < 0:
                return fail_syntax("unclosed string")
            qval_unesc = UNESC_RE.sub(_unescape_match, qval)
            qbase = qval_unesc.lstrip("!+-?~")
            if is_key and qbase in ("BootSequence", "FixedBootSequence"):
                return fail_syntax(f"quoted {qbase} keyword")
            if in_bs and is_key and (
                qval_unesc == "cset" or (saw_prefix and CSET_NEXT_RE.match(qval_unesc))
            ):
                return fail_syntax("quoted cset keyword in BootSequence")
            if in_bs and bracket_depth == 1 and brace_depth == 0:
                side = bad_target_side(qval)
                if side is not None:
                    return fail_syntax(
                        f"unexpected target {side} Master Playback Volume in quoted token in BootSequence",
                        side,
                    )
                if is_key:
                    return fail_syntax("unexpected quoted token in BootSequence")
            next_q_i = skip_ws_comments(text, end_i)
            if is_key and next_q_i < n and text[next_q_i] == ".":
                expect_key = False
                key_dot_cont = True
            elif not is_key:
                if next_q_i >= n or text[next_q_i] != "=":
                    expect_key = True
                key_dot_cont = False
            else:
                expect_key = False
                key_dot_cont = False
            after_eq = False
            saw_prefix = False
            i = end_i
            continue
        if ch == "{":
            if in_bs:
                return fail_syntax("nested '{' block inside BootSequence")
            brace_depth += 1
            expect_key = True
            after_eq = False
            saw_prefix = False
            key_dot_cont = False
            i += 1
            continue
        if ch == "}":
            brace_depth -= 1
            if brace_depth < 0:
                return fail_syntax("unmatched '}'")
            expect_key = True
            after_eq = False
            saw_prefix = False
            key_dot_cont = False
            i += 1
            continue
        if ch == "[":
            if in_bs:
                return fail_syntax("nested '[' block inside BootSequence")
            bracket_depth += 1
            expect_key = True
            after_eq = False
            saw_prefix = False
            key_dot_cont = False
            i += 1
            continue
        if ch == "]":
            if bracket_depth <= 0:
                return fail_syntax("unmatched ']'")
            bracket_depth -= 1
            if in_bs and bracket_depth == 0 and brace_depth == 0:
                in_bs = False
            expect_key = True
            after_eq = False
            saw_prefix = False
            key_dot_cont = False
            i += 1
            continue
        if ch == "<":
            if in_bs:
                return fail_syntax("ALSA '<...>' include directive inside BootSequence")
            return fail_syntax("ALSA '<...>' include directive")

        start = i
        while i < n and text[i] not in " \t\r\n\f\v#{}\"'[]=;,<":
            i += 1
        word = text[start:i]
        is_key = expect_key or key_dot_cont or word.startswith(".")
        base_word = word.lstrip("!+-?~")
        seg_prefixed = False
        segments = []
        for seg in word.split("."):
            if not seg:
                continue
            stripped = seg.lstrip("!+-?~")
            if stripped != seg:
                seg_prefixed = True
            if stripped:
                segments.append(stripped)
        is_prefixed = seg_prefixed

        if is_key and is_prefixed and base_word == "":
            saw_prefix = True
            if key_dot_cont:
                expect_key = False
            continue

        has_bs_seg = "BootSequence" in segments
        has_fbs_seg = "FixedBootSequence" in segments

        if is_key and has_bs_seg:
            if is_prefixed or saw_prefix:
                return fail_syntax("prefixed BootSequence keyword")
            if key_dot_cont or base_word != "BootSequence":
                return fail_syntax(f"dotted {base_word} keyword")
            if in_bs or brace_depth > 0 or bracket_depth > 0:
                return fail_syntax("nested BootSequence block")
            if seen_bs:
                return fail_syntax("duplicate BootSequence block")
            k = skip_ws_comments_eq(text, i)
            if k >= n or text[k] != "[":
                return fail_syntax("BootSequence not followed by '['")
            seen_bs = True
            in_bs = True
            bracket_depth = 1
            expect_key = True
            after_eq = False
            saw_prefix = False
            key_dot_cont = False
            i = k + 1
            continue

        if is_key and has_fbs_seg:
            if is_prefixed or saw_prefix:
                return fail_syntax("prefixed FixedBootSequence keyword")
            if key_dot_cont or base_word != "FixedBootSequence":
                return fail_syntax(f"dotted {base_word} keyword")
            if in_bs:
                return fail_syntax("FixedBootSequence inside BootSequence")
            k = skip_ws_comments_eq(text, i)
            if k >= n or text[k] != "[":
                return fail_syntax("FixedBootSequence not followed by '['")
            body, end_k = scan_bracket_block(text, k)
            if end_k == -2:
                return fail_syntax("ALSA '<...>' include directive inside FixedBootSequence")
            if end_k < 0:
                return fail_syntax("unclosed FixedBootSequence block")
            hit_side = fixed_bs_target_side(body)
            if hit_side is not None:
                return fail_syntax(
                    f"target {hit_side} Master Playback Volume inside FixedBootSequence",
                    hit_side,
                )
            expect_key = True
            after_eq = False
            saw_prefix = False
            key_dot_cont = False
            i = end_k
            continue

        if in_bs and (is_key or after_eq):
            if base_word == "If" or base_word.startswith("If."):
                return fail_syntax("If block inside BootSequence")
            if base_word == "Include" or base_word.startswith("Include."):
                return fail_syntax("Include directive inside BootSequence")
        if in_bs and is_key and (is_prefixed or saw_prefix) and CSET_NEXT_RE.match(base_word):
            return fail_syntax("prefixed cset keyword in BootSequence")

        if in_bs and bracket_depth == 1 and brace_depth == 0 and word == "cset":
            i = skip_ws_comments_eq(text, i)
            if i >= n or text[i] in "];," or CSET_NEXT_RE.match(text, i):
                errors.append(("", "cset command missing argument in BootSequence"))
                expect_key = True
                after_eq = False
                saw_prefix = False
                key_dot_cont = False
                continue
            if text[i] in ('"', "'"):
                q = text[i]
                raw_payload, content_start, end_i = scan_quoted(text, i)
                if end_i < 0:
                    return fail_syntax("unclosed string in BootSequence")
                if LINE_CONT_RE.search(raw_payload):
                    return fail_syntax(
                        "line continuation inside quoted cset argument in BootSequence",
                        bad_target_side(raw_payload) or "",
                    )
                if end_i < n and text[end_i] not in " \t\r\n\f\v#];,":
                    return fail_syntax(
                        "unexpected trailing characters after quoted cset argument in BootSequence",
                        bad_target_side(raw_payload) or "",
                    )
                kind, side, tok, span, err = classify_cset_payload(raw_payload, q, content_start)
                if kind != "ignore":
                    if tok is not None and side in values:
                        values[side].append(tok)
                    if kind == "malformed":
                        if side:
                            bad_sides.add(side)
                        errors.append((side or "", err))
                    elif kind == "stale":
                        stale_sides.add(side)
                        spans.append(span)
                k = end_i
                while k < n and text[k] in " \t\f\v":
                    k += 1
                if k < n and text[k] not in "\r\n#];,":
                    if not CSET_NEXT_RE.match(text, k):
                        if side:
                            bad_sides.add(side)
                        errors.append(
                            (side or "", "unexpected trailing token after cset argument in BootSequence")
                        )
                expect_key = True
                after_eq = False
                saw_prefix = False
                key_dot_cont = False
                i = end_i
                continue

            # Unquoted cset argument: collect up to EOL, '#', ']', ';', or next cset.
            # Keep commas so iface=MIXER,name='Left Master Playback Volume' 255
            # is inspected in full rather than truncated at ','.
            arg_start = i
            while i < n and text[i] not in "\r\n#];":
                if text[i] == "<":
                    return fail_syntax("ALSA '<...>' include directive inside BootSequence")
                if text[i] in " \t\f\v":
                    k = i
                    while k < n and text[k] in " \t\f\v":
                        k += 1
                    if k < n and CSET_NEXT_RE.match(text, k):
                        break
                    i = k
                    continue
                if text[i] in ('"', "'"):
                    _, _, q_end = scan_quoted(text, i)
                    if q_end < 0:
                        return fail_syntax("unclosed string in BootSequence")
                    i = q_end
                    continue
                i += 1
            side = bad_target_side(text[arg_start:i])
            if side is not None:
                bad_sides.add(side)
                errors.append((side, f"unquoted cset argument for {side} Master Playback Volume"))
            expect_key = True
            after_eq = False
            saw_prefix = False
            key_dot_cont = False
            continue

        next_w_i = skip_ws_comments(text, i)
        if is_key and word.rstrip("!+-?~").endswith("."):
            expect_key = False
            key_dot_cont = True
            saw_prefix = word[-1] in "!+-?~"
            after_eq = False
            continue
        if is_key and (next_w_i < n and text[next_w_i] == "."):
            expect_key = False
            key_dot_cont = True
        elif not is_key:
            if next_w_i >= n or text[next_w_i] != "=":
                expect_key = True
            key_dot_cont = False
        else:
            expect_key = False
            key_dot_cont = False
        after_eq = False
        saw_prefix = False

    if in_bs:
        return fail_syntax("unclosed BootSequence block")
    if bracket_depth != 0 or brace_depth != 0:
        return fail_syntax("unclosed block")

    if errors:
        return "malformed", format_sides(bad_sides), errors[0][1], values, []

    missing = [s for s in TARGET_SIDES if not values[s]]
    if missing:
        return "malformed", "/".join(missing), "missing " + " and ".join(missing), values, []

    if spans:
        sides_str = format_sides(stale_sides)
        return "stale", sides_str, sides_str, values, spans

    return "ok", "", "", values, []


def transform_bytes(data, spans):
    parts = []
    pos = 0
    for start, end in sorted(spans):
        if data[start:end] != b"255":
            raise ValueError("internal span mismatch")
        parts.append(data[pos:start])
        parts.append(b"191")
        pos = end
    parts.append(data[pos:])
    return b"".join(parts)


def main(argv):
    if len(argv) < 3:
        return 2
    mode = argv[1]
    path = argv[2]

    if mode == "inspect":
        fst, data = read_regular(path)
        if fst != "readable":
            print(f"{fst}\n\n")
            return 0
        status, sides, detail, _, _ = parse_bootsequence(data)
        print(f"{status}\n{sides}\n{detail}")
        return 0

    if mode == "values":
        # Emits active raw tokens found even when status == "malformed"
        # (so callers/tests can inspect malformed tokens like 200, 191,255,
        # bogus), while suppressing output on binary.
        if len(argv) < 4 or argv[3] not in TARGET_SIDES:
            return 0
        side = argv[3]
        fst, data = read_regular(path)
        if fst != "readable":
            return 0
        status, _, _, values, _ = parse_bootsequence(data)
        if status == "binary":
            return 0
        for tok in values[side]:
            print(sanitize(tok))
        return 0

    if mode == "fingerprint":
        fst, data, st = read_regular_meta(path)
        if fst != "readable":
            return 1
        print(file_fingerprint(st, data))
        return 0

    if mode == "fsync-dir":
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
        return 0

    if mode == "transform":
        dst = argv[3] if len(argv) >= 4 else "-"
        fst, data, src_st = read_regular_meta(path)
        if fst != "readable":
            return 1
        status, _, _, _, spans = parse_bootsequence(data)
        if status != "stale":
            return 1
        out = transform_bytes(data, spans)
        if dst == "-":
            sys.stdout.buffer.write(out)
            sys.stdout.buffer.flush()
            return 0
        fd = os.open(dst, os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            fst_dst = os.fstat(fd)
            if not stat.S_ISREG(fst_dst.st_mode):
                return 1
            os.ftruncate(fd, 0)
            view = memoryview(out)
            written = 0
            while written < len(out):
                nbytes = os.write(fd, view[written:])
                if nbytes <= 0:
                    return 1
                written += nbytes
            try:
                os.fchown(fd, src_st.st_uid, src_st.st_gid)
            except PermissionError:
                if os.geteuid() == 0:
                    return 1
            os.fchmod(fd, stat.S_IMODE(src_st.st_mode))
            os.fsync(fd)
        finally:
            os.close(fd)
        print(file_fingerprint(src_st, data))
        return 0

    if mode == "compare-backup":
        if len(argv) < 4:
            print("ERROR")
            return 4
        backup_path = argv[3]
        lst_live, live_data = read_regular(path)
        if lst_live == "unreadable":
            print("UNREADABLE")
            return 3
        if lst_live != "readable":
            print("ERROR")
            return 4
        lst_bak, bak_data = read_regular(backup_path)
        if lst_bak == "unreadable":
            print("UNREADABLE")
            return 3
        if lst_bak in ("missing", "symlink", "non_regular", "error"):
            print("BAD_PATH")
            return 2
        if lst_bak == "empty":
            print("CORRUPT_BACKUP")
            return 5
        b_status, _, _, _, b_spans = parse_bootsequence(bak_data)
        if b_status in ("binary", "malformed", "error"):
            print("CORRUPT_BACKUP")
            return 5
        if b_status == "ok" and bak_data == live_data:
            print("MATCH")
            return 0
        if b_status == "stale" and transform_bytes(bak_data, b_spans) == live_data:
            print("MATCH")
            return 0
        print("MISMATCH")
        return 1

    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except Exception:
        if len(sys.argv) >= 2 and sys.argv[1] == "inspect":
            print("error\n\nBootSequence parser failed")
            sys.exit(0)
        if len(sys.argv) >= 2 and sys.argv[1] == "compare-backup":
            print("ERROR")
        sys.exit(4)
PYEOF

# Check BootSequence target file safety without opening symlinks, FIFOs,
# devices, directories, unreadable files, or empty files.
ssm4567_bootsequence_file_state() {
    local f="${1:-}" parent="" prev=""
    [ -n "$f" ] || {
        printf '%s\n' "missing"
        return 0
    }
    if [ -L "$f" ]; then
        printf '%s\n' "symlink"
        return 0
    fi
    parent="$(dirname -- "$f")"
    while [ "$parent" != "$prev" ]; do
        if [ -d "$parent" ] && [ ! -x "$parent" ]; then
            printf '%s\n' "unreadable"
            return 0
        fi
        prev="$parent"
        parent="$(dirname -- "$parent")"
    done
    if [ ! -e "$f" ]; then
        printf '%s\n' "missing"
    elif [ ! -f "$f" ]; then
        printf '%s\n' "non_regular"
    elif [ ! -r "$f" ]; then
        printf '%s\n' "unreadable"
    elif [ ! -s "$f" ]; then
        printf '%s\n' "empty"
    else
        printf '%s\n' "readable"
    fi
    return 0
}

# Print 3 newline-separated fields for the SSM4567 top-level BootSequence file:
#   line 1: status (ok|stale|symlink|missing|non_regular|unreadable|empty|binary|malformed|error)
#   line 2: affected side(s) (Left|Right|Left/Right or empty)
#   line 3: detail (sanitized single-line reason or empty)
# Always returns 0 and fails closed (status=error) when python3 is missing.
ssm4567_bootsequence_inspect() {
    local f="${1:-}" state="" out="" rc=0
    state="$(ssm4567_bootsequence_file_state "$f")"
    if [ "$state" != "readable" ]; then
        printf '%s\n\n\n' "$state"
        return 0
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        printf '%s\n\n%s\n' "error" "python3 unavailable"
        return 0
    fi
    out="$(python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" inspect "$f" 2> /dev/null)" || rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
        printf '%s\n\n%s\n' "error" "BootSequence parser failed"
        return 0
    fi
    printf '%s\n' "$out"
    return 0
}

# Format the shared human-readable message for a BootSequence inspect result
# so --check and diagnose-audio.sh never drift in wording or remedies.
ssm4567_bootsequence_message() {
    local status="${1:-error}" sides="${2:-}" detail="${3:-}" f="${4:-}"
    local reinstall_hint="inspect or reinstall alsa-ucm-conf (sudo apt install --reinstall alsa-ucm-conf) before re-running sudo ./audio/install-audio.sh --install"
    case "$status" in
        ok)
            printf 'SSM4567 UCM BootSequence Master Playback Volume 191 (0 dB): %s\n' "$f"
            ;;
        stale)
            printf 'SSM4567 UCM BootSequence sets %s Master Playback Volume to 255 (+24 dB, near full-scale): %s — re-run sudo ./audio/install-audio.sh --install to patch to 191\n' "${sides:-Left/Right}" "$f"
            ;;
        symlink)
            printf 'SSM4567 top-level UCM conf is a symlink (%s): refusing to follow or rewrite; %s\n' "$f" "$reinstall_hint"
            ;;
        missing)
            printf 'SSM4567 top-level UCM conf missing (%s): cannot verify BootSequence gain — reinstall alsa-ucm-conf (sudo apt install --reinstall alsa-ucm-conf) before re-running sudo ./audio/install-audio.sh --install\n' "$f"
            ;;
        non_regular)
            printf 'SSM4567 top-level UCM conf is not a regular file (%s): cannot verify BootSequence gain — %s\n' "$f" "$reinstall_hint"
            ;;
        unreadable)
            printf 'SSM4567 top-level UCM conf unreadable (%s): cannot verify BootSequence gain — check permissions or reinstall alsa-ucm-conf (sudo apt install --reinstall alsa-ucm-conf) before re-running sudo ./audio/install-audio.sh --install\n' "$f"
            ;;
        empty)
            printf 'SSM4567 top-level UCM conf empty (%s): cannot verify BootSequence gain — reinstall alsa-ucm-conf (sudo apt install --reinstall alsa-ucm-conf) before re-running sudo ./audio/install-audio.sh --install\n' "$f"
            ;;
        binary)
            printf 'SSM4567 top-level UCM conf contains NUL/binary bytes (%s): cannot verify BootSequence gain — %s\n' "$f" "$reinstall_hint"
            ;;
        malformed)
            printf 'SSM4567 UCM BootSequence Master Playback Volume is malformed in %s (%s): %s\n' "$f" "${detail:-invalid BootSequence}" "$reinstall_hint"
            ;;
        *)
            printf 'SSM4567 UCM BootSequence could not be verified in %s (%s): ensure python3 is available and inspect the file before re-running sudo ./audio/install-audio.sh --install\n' "$f" "${detail:-parser error}"
            ;;
    esac
}

# Print every active top-level BootSequence raw token for Left or Right,
# one per line. Uses the same strict python3 -I parser as inspect/transform.
# Returns 0 with empty stdout on invalid side, missing/unreadable/symlink/
# non-regular/empty/binary/no-match; returns non-zero when python3 is
# unavailable or fails.
ssm4567_boot_master_values() {
    local f="${1:-}" side="${2:-}" state=""
    case "$side" in
        Left | Right) ;;
        *) return 0 ;;
    esac
    state="$(ssm4567_bootsequence_file_state "$f")"
    [ "$state" = "readable" ] || return 0
    command -v python3 > /dev/null 2>&1 || return 1
    python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" values "$f" "$side" 2> /dev/null
}

# Compare live target $1 against recorded backup $2:
#   0: MATCH (live equals transform(backup) or equals ok backup byte-for-byte)
#   1: MISMATCH (valid ok/stale backup differs from live; baseline should refresh)
#   2: BAD_PATH (backup missing, symlink, or non-regular file)
#   3: UNREADABLE (live or backup permission denied even after sudo -n retry)
#   4: ERROR (python3 unavailable, sudo/wrapper failure, or sentinel mismatch)
#   5: CORRUPT_BACKUP (backup empty, binary, malformed, or parser error)
ssm4567_bootsequence_compare_backup() {
    local live="${1:-}" backup="${2:-}" out="" rc=0 has_py=0
    if command -v python3 > /dev/null 2>&1; then
        has_py=1
        out="$(python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" compare-backup "$live" "$backup" 2> /dev/null)" || rc=$?
        case "$rc:$out" in
            0:MATCH | 1:MISMATCH | 2:BAD_PATH | 5:CORRUPT_BACKUP) return "$rc" ;;
            3:UNREADABLE) ;;
            *) return 4 ;;
        esac
    fi
    if sudo -n true 2> /dev/null; then
        out=""
        rc=0
        out="$(sudo -n python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" compare-backup "$live" "$backup" 2> /dev/null)" || rc=$?
        case "$rc:$out" in
            0:MATCH | 1:MISMATCH | 2:BAD_PATH | 3:UNREADABLE | 5:CORRUPT_BACKUP) return "$rc" ;;
            *) return 4 ;;
        esac
    fi
    [ "$has_py" = "1" ] && return 3
    return 4
}

# Print "<mgr>:<pkg>=<ver>" when $1 is owned by exactly one distro package
# (dpkg/rpm/pacman). Exit codes:
#   0: owned (pkg_id printed on stdout)
#   1: confirmed unowned by installed package manager(s) (empty stdout)
#   2: unknown/error/tool missing/DB locked/diversion/multi-owner (empty stdout)
ssm4567_bootsequence_pkg_id() {
    local LC_ALL=C f="${1:-}" real_f="" out="" rc=0 line="" pkg="" path_part="" ver="" count=0
    local any_mgr=0 saw_unowned=0 pac_q=""
    [ -n "$f" ] || return 2
    real_f="$(LC_ALL=C realpath -e -- "$f" 2> /dev/null)" || return 2
    if command -v dpkg-query > /dev/null 2>&1; then
        any_mgr=1
        rc=0
        out="$(LC_ALL=C dpkg-query -S -- "$real_f" 2>&1)" || rc=$?
        if [ "$rc" -ne 0 ]; then
            if [ "$rc" -eq 1 ] && [[ "$out" == *"no path found matching pattern"* ]]; then
                saw_unowned=1
            else
                return 2
            fi
        elif [ -n "$out" ]; then
            count=0
            pkg=""
            while IFS= read -r line || [ -n "$line" ]; do
                [ -n "$line" ] || continue
                case "$line" in
                    "diversion by "*" from: $real_f" | "diversion by "*" to: $real_f" | "local diversion from: $real_f" | "local diversion to: $real_f")
                        return 2
                        ;;
                    "diversion by "* | "local diversion "*)
                        continue
                        ;;
                    *": "*) ;;
                    *)
                        return 2
                        ;;
                esac
                path_part="${line#*: }"
                [ "$path_part" = "$real_f" ] || continue
                pkg="${line%%: *}"
                if [ "$pkg" = "$line" ] || [ -z "$pkg" ] || [[ "$pkg" == *[[:space:],]* ]]; then
                    return 2
                fi
                count=$((count + 1))
                if [ "$count" -gt 1 ]; then
                    return 2
                fi
            done <<< "$out"
            if [ "$count" -eq 1 ]; then
                ver="$(LC_ALL=C dpkg-query -W -f='${Version}' -- "$pkg" 2> /dev/null)" || return 2
                if [ -z "$ver" ] || [[ "$ver" == *[[:space:]]* ]]; then
                    return 2
                fi
                printf 'dpkg:%s=%s\n' "$pkg" "$ver"
                return 0
            fi
            saw_unowned=1
        else
            return 2
        fi
    fi
    if command -v rpm > /dev/null 2>&1; then
        any_mgr=1
        rc=0
        out="$(LC_ALL=C rpm -qf --qf '%{NAME}=%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' -- "$real_f" 2>&1)" || rc=$?
        if [ "$rc" -ne 0 ]; then
            if [[ "$out" == *"is not owned by any package"* ]]; then
                saw_unowned=1
            else
                return 2
            fi
        elif [ -n "$out" ]; then
            local rpm_line=""
            count=0
            while IFS= read -r line || [ -n "$line" ]; do
                [ -n "$line" ] || continue
                case "$line" in
                    *"is not owned by any package"*)
                        saw_unowned=1
                        rpm_line=""
                        count=0
                        break
                        ;;
                esac
                rpm_line="$line"
                count=$((count + 1))
                if [ "$count" -gt 1 ]; then
                    return 2
                fi
            done <<< "$out"
            if [ "$count" -eq 1 ]; then
                if [[ "$rpm_line" == *=* ]] && [[ "$rpm_line" != *[[:space:]]* ]]; then
                    printf 'rpm:%s\n' "$rpm_line"
                    return 0
                fi
                return 2
            fi
            [ "$saw_unowned" -eq 1 ] || return 2
        else
            return 2
        fi
    fi
    if command -v pacman > /dev/null 2>&1; then
        any_mgr=1
        rc=0
        out="$(LC_ALL=C pacman -Qoq -- "$real_f" 2>&1)" || rc=$?
        if [ "$rc" -ne 0 ]; then
            if [[ "$out" == *"No package owns"* ]]; then
                saw_unowned=1
            else
                return 2
            fi
        elif [ -n "$out" ]; then
            local pac_pkg=""
            count=0
            while IFS= read -r line || [ -n "$line" ]; do
                [ -n "$line" ] || continue
                pac_pkg="$line"
                count=$((count + 1))
                if [ "$count" -gt 1 ]; then
                    return 2
                fi
            done <<< "$out"
            if [ "$count" -eq 1 ] && [[ "$pac_pkg" != *[[:space:]]* ]]; then
                pac_q="$(LC_ALL=C pacman -Q -- "$pac_pkg" 2> /dev/null)" || return 2
                ver="$(LC_ALL=C awk 'NR==1 {print $2}' <<< "$pac_q")" || return 2
                if [ -z "$ver" ] || [[ "$ver" == *[[:space:]]* ]]; then
                    return 2
                fi
                printf 'pacman:%s=%s\n' "$pac_pkg" "$ver"
                return 0
            fi
            return 2
        else
            return 2
        fi
    fi
    if [ "$any_mgr" -eq 1 ] && [ "$saw_unowned" -eq 1 ]; then
        return 1
    fi
    return 2
}

# Compare $1 against distro integrity metadata for $2 (<mgr>:<pkg>=<ver>).
# Used for pre-provenance legacy manifest records lacking bootsequence_pkg_id
# and whenever package provenance changes (rec_pkg != cur_pkg). Exit codes:
#   0: verified unmodified shipped file
#   1: verified modified (digest/size/content mismatch on exact path)
#   2: indeterminate / missing metadata / error (fail closed; never stamp)
ssm4567_bootsequence_pkg_matches_shipped() {
    local LC_ALL=C f="${1:-}" pkg_id="${2:-}" mgr="" rest="" pkg=""
    # Trusted-env test seam; production default is /var/lib/dpkg/info.
    local dpkg_info_dir="${CROS_DPKG_INFO_DIR:-/var/lib/dpkg/info}"
    local real_f="" rel_f="" md5file="" binpkg="" expected="" actual_line="" actual=""
    local md5_rc=0 rpm_out="" rpm_rc=0 rpm_line="" rpm_flags="" saw_file=0 saw_sibling=0 saw_unknown=0
    local pac_out="" pac_rc=0 pac_line="" has_summary=0
    [ -n "$f" ] && [ -n "$pkg_id" ] || return 2
    mgr="${pkg_id%%:*}"
    rest="${pkg_id#*:}"
    pkg="${rest%%=*}"
    if [ "$mgr" = "$pkg_id" ] || [ -z "$pkg" ] || [[ "$pkg" == */* ]] || [[ "$pkg" == *..* ]]; then
        return 2
    fi
    real_f="$(LC_ALL=C realpath -e -- "$f" 2> /dev/null)" || return 2
    rel_f="${real_f#/}"
    [ -n "$rel_f" ] || return 2
    case "$mgr" in
        dpkg)
            md5file="${dpkg_info_dir}/${pkg}.md5sums"
            if { [ ! -f "$md5file" ] || [ ! -r "$md5file" ]; } && command -v dpkg-query > /dev/null 2>&1; then
                binpkg="$(LC_ALL=C dpkg-query -W -f='${binary:Package}' -- "$pkg" 2> /dev/null || true)"
                if [ -n "$binpkg" ] && [[ "$binpkg" != */* ]] && [[ "$binpkg" != *..* ]] && [ -f "${dpkg_info_dir}/${binpkg}.md5sums" ] && [ -r "${dpkg_info_dir}/${binpkg}.md5sums" ]; then
                    md5file="${dpkg_info_dir}/${binpkg}.md5sums"
                fi
            fi
            [ -f "$md5file" ] && [ -r "$md5file" ] || return 2
            command -v md5sum > /dev/null 2>&1 || return 2
            command -v python3 > /dev/null 2>&1 || return 2
            expected="$(
                python3 -I - "$md5file" "$rel_f" << 'PY' 2> /dev/null
import re, sys

md5file, rel_f = sys.argv[1], sys.argv[2]
hex_re = re.compile(r"^[0-9a-fA-F]{32}$")
matches = []

def unescape_gnu(s):
    out = []
    i = 0
    n = len(s)
    while i < n:
        ch = s[i]
        if ch == "\\" and i + 1 < n:
            nxt = s[i + 1]
            if nxt == "n":
                out.append("\n")
            elif nxt == "r":
                out.append("\r")
            elif nxt == "\\":
                out.append("\\")
            else:
                out.append("\\" + nxt)
            i += 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)

try:
    with open(md5file, "r", encoding="latin-1", newline="\n") as fh:
        for raw in fh:
            line = raw.rstrip("\r\n")
            if not line:
                continue
            escaped = False
            if line.startswith("\\"):
                escaped = True
                line = line[1:]
            m = re.match(r"^([0-9a-fA-F]{32})[ \t][ *](.*)$", line)
            if not m:
                continue
            digest, path = m.group(1), m.group(2)
            if escaped:
                path = unescape_gnu(path)
            if path.startswith("./"):
                path = path[2:]
            if path == rel_f:
                matches.append(digest)
except OSError:
    sys.exit(2)
if len(matches) != 1 or not hex_re.match(matches[0]):
    sys.exit(2)
print(matches[0].lower())
PY
            )" || md5_rc=$?
            [ "$md5_rc" -eq 0 ] || return 2
            [[ "$expected" =~ ^[0-9a-fA-F]{32}$ ]] || return 2
            actual_line="$(LC_ALL=C md5sum -- "$real_f" 2> /dev/null)" || return 2
            actual="${actual_line#\\}"
            actual="${actual%%[[:space:]]*}"
            [[ "$actual" =~ ^[0-9a-fA-F]{32}$ ]] || return 2
            if [ "${actual,,}" = "${expected,,}" ]; then
                return 0
            fi
            return 1
            ;;
        rpm)
            command -v rpm > /dev/null 2>&1 || return 2
            rpm_out="$(LC_ALL=C rpm -Vf -- "$real_f" 2>&1)" || rpm_rc=$?
            if [ "$rpm_rc" -eq 0 ]; then
                return 0
            fi
            if [ -z "$rpm_out" ] || [[ "$rpm_out" == *"is not owned by any package"* ]] || [[ "$rpm_out" == *"error:"* ]] || [[ "$rpm_out" == *"cannot open"* ]]; then
                return 2
            fi
            local rpm_line_lc="" rpm_tail="" rpm_prefix_re='^([SM5DLUGTP.?]{8,9}|missing)[[:space:]]+([cdglr][[:space:]]+)?'
            while IFS= read -r rpm_line || [ -n "$rpm_line" ]; do
                [ -n "$rpm_line" ] || continue
                rpm_line_lc="${rpm_line,,}"
                if [[ "$rpm_line" =~ $rpm_prefix_re ]] && [[ "$rpm_line" == *" $real_f" ]]; then
                    rpm_tail="${rpm_line%"$real_f"}"
                    if [[ "$rpm_tail" =~ ${rpm_prefix_re}$ ]]; then
                        saw_file=1
                        rpm_flags="${rpm_line%%[[:space:]]*}"
                        if [[ "$rpm_flags" =~ ^[SM5DLUGTP.?]{8,9}$ ]] && [[ "$rpm_flags" == *5* ]]; then
                            return 1
                        fi
                        return 2
                    else
                        saw_sibling=1
                    fi
                elif [[ "$rpm_line" =~ ^([SM5DLUGTP.?]{8,9}|missing)[[:space:]] ]] || [[ "$rpm_line_lc" == "unsatisfied dependencies"* ]]; then
                    saw_sibling=1
                else
                    saw_unknown=1
                fi
            done <<< "$rpm_out"
            if [ "$saw_file" -eq 0 ] && [ "$saw_sibling" -eq 1 ] && [ "$saw_unknown" -eq 0 ]; then
                return 0
            fi
            return 2
            ;;
        pacman)
            command -v pacman > /dev/null 2>&1 || return 2
            pac_out="$(LC_ALL=C pacman -Qkk -- "$pkg" 2>&1)" || pac_rc=$?
            if [ "$pac_rc" -ne 0 ] && [ "$pac_rc" -ne 1 ]; then
                return 2
            fi
            local pac_out_lc="${pac_out,,}" pac_rest="" saw_target_mismatch=0 saw_target_other=0
            if [ -z "$pac_out" ] || [[ "$pac_out_lc" == *"error:"* ]] || [[ "$pac_out_lc" == *"was not found"* ]] || [[ "$pac_out_lc" == *"no mtree"* ]] || [[ "$pac_out_lc" == *"could not open"* ]]; then
                return 2
            fi
            while IFS= read -r pac_line || [ -n "$pac_line" ]; do
                [ -n "$pac_line" ] || continue
                if [[ "$pac_line" == "${pkg}: "* ]]; then
                    pac_rest="${pac_line#"${pkg}: "}"
                    if [[ "$pac_rest" =~ ^[0-9]+\ total\ files,\ [0-9]+\ altered\ files([[:space:]]|$) ]]; then
                        has_summary=1
                    fi
                fi
                if [[ "$pac_line" == "warning: ${pkg}: "* ]] && [[ "$pac_line" != "warning: ${pkg}: /"* ]]; then
                    return 2
                fi
                if [[ "$pac_line" == "warning: ${pkg}: ${real_f} ("* ]]; then
                    if [[ "$pac_line" =~ (Size|MD5\ checksum|SHA256\ checksum|Content)\ mismatch ]]; then
                        saw_target_mismatch=1
                    else
                        saw_target_other=1
                    fi
                elif [[ "$pac_line" == "warning: ${pkg}: ${real_f}" ]] || [[ "$pac_line" == "warning: ${pkg}: ${real_f}"[[:space:]:\(]* ]]; then
                    saw_target_other=1
                fi
            done <<< "$pac_out"
            if [ "$saw_target_mismatch" -eq 1 ]; then
                return 1
            fi
            if [ "$saw_target_other" -eq 1 ]; then
                return 2
            fi
            if [ "$has_summary" -eq 1 ]; then
                return 0
            fi
            return 2
            ;;
        *)
            return 2
            ;;
    esac
}

ssm4567_bootsequence_manifest_get_pkg_id() {
    local target="${1:-}" out="" rc=0
    if ! command -v python3 > /dev/null 2>&1; then
        return 2
    fi
    out="$(manifest_python "$_MANIFEST_PY_HELPERS"'
target = sys.argv[2]
data = load_or_exit(sys.argv[1])
reject_non_object_records(data, sys.argv[1], 2)
query_key = _target_key_safe(target)
if query_key is None or _path_unusable(target):
    sys.exit(2)
matching = [rec for rec in data.get("records", []) if _record_matches_key(rec, query_key)]
for rec in matching:
    if components_problem(rec) == "shape":
        print(f"Error: corrupt install manifest {sys.argv[1]}: \"components\" is not a list of non-empty strings", file=sys.stderr)
        sys.exit(2)
    if not valid_record(rec) or _record_drifted(rec):
        sys.exit(2)
if len(matching) != 1:
    sys.exit(2)
pkg_id = matching[0].get("bootsequence_pkg_id", "")
if not isinstance(pkg_id, str):
    sys.exit(2)
print(pkg_id)
' "$MANIFEST_FILE" "$target")" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    printf '%s\n' "$out"
    return 0
}

ssm4567_bootsequence_manifest_set_pkg_id() {
    local target="${1:-}" pkg_id="${2:-}"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        return 0
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        return 1
    fi
    sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, target, pkg_id = sys.argv[1], sys.argv[2], sys.argv[3]
if pkg_id and not re.fullmatch(r"(dpkg|rpm|pacman):[^\s=]+=[\x21-\x7e]+", pkg_id):
    print(f"Error: invalid bootsequence_pkg_id value: {pkg_id!r}", file=sys.stderr)
    sys.exit(2)
data = load_for_write_or_exit(mp)
query_key = _target_key_safe(target)
if query_key is None or _path_unusable(target):
    sys.exit(1)
matching = [rec for rec in data.get("records", []) if _record_matches_key(rec, query_key)]
for rec in matching:
    if components_problem(rec) == "shape":
        sys.exit(1)
    if not valid_record(rec) or _record_drifted(rec):
        sys.exit(1)
if len(matching) != 1:
    sys.exit(1)
rec = matching[0]
if "bootsequence_pkg_id" in rec and not isinstance(rec["bootsequence_pkg_id"], str):
    print(f"Error: corrupt install manifest {mp}: \"bootsequence_pkg_id\" is not a string", file=sys.stderr)
    sys.exit(2)
if pkg_id:
    if rec.get("bootsequence_pkg_id") != pkg_id:
        rec["bootsequence_pkg_id"] = pkg_id
        save_or_exit(mp, data)
elif "bootsequence_pkg_id" in rec:
    rec.pop("bootsequence_pkg_id", None)
    save_or_exit(mp, data)
' "$MANIFEST_FILE" "$target" "$pkg_id"
}

ssm4567_bootsequence_fingerprint() {
    local f="${1:-}" fp=""
    if [ -r "$f" ]; then
        fp="$(python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" fingerprint "$f" 2> /dev/null)" || return 1
    else
        fp="$(sudo python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" fingerprint "$f" 2> /dev/null)" || return 1
    fi
    [ -n "$fp" ] || return 1
    printf '%s\n' "$fp"
}

ssm4567_bootsequence_refresh_baseline() {
    local f="$1" cur_pkg="${2:-}" cur_pkg_rc="${3:-1}" reason_msg="${4:-}" expected_fp="${5:-}"
    local has_expected_fp=0 pre_fp="" cur_fp="" post_fp="" post_pkg="" post_pkg_rc=0
    local chk_out="" chk_status="" chk_sides="" chk_detail="" chk_msg=""
    [ "$#" -ge 5 ] && has_expected_fp=1
    log_info "  $reason_msg"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would refresh backup baseline for $(printf '%q' "$f") (current file already at 191)"
        return 0
    fi
    if ! pre_fp="$(ssm4567_bootsequence_fingerprint "$f")" || [ -z "$pre_fp" ]; then
        log_error "  Failed to fingerprint $f before refreshing backup baseline"
        return 1
    fi
    if [ "$has_expected_fp" -eq 1 ]; then
        if [ -z "$expected_fp" ]; then
            log_warn "  Missing pre-check fingerprint for $f; refusing to refresh backup baseline or stamp package provenance"
            return 1
        fi
        if [ "$pre_fp" != "$expected_fp" ]; then
            log_warn "  $f changed between package-content verification and backup baseline refresh; aborting without refreshing backup or stamping provenance"
            return 1
        fi
    fi
    if [ -r "$f" ]; then
        chk_out="$(ssm4567_bootsequence_inspect "$f")"
    else
        chk_out="$(sudo python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" inspect "$f" 2> /dev/null || printf 'error\n\nunreadable\n')"
    fi
    {
        IFS= read -r chk_status || true
        IFS= read -r chk_sides || true
        IFS= read -r chk_detail || true
    } <<< "$chk_out"
    if [ "$chk_status" != "ok" ]; then
        chk_msg="$(ssm4567_bootsequence_message "$chk_status" "$chk_sides" "$chk_detail" "$f")"
        log_error "  $f is no longer verified ok (191) before backup baseline refresh ($chk_msg); refusing to refresh"
        return 1
    fi
    if ! cur_fp="$(ssm4567_bootsequence_fingerprint "$f")" || [ "$cur_fp" != "$pre_fp" ]; then
        log_error "  $f changed during backup baseline refresh pre-check; aborting without refreshing backup"
        return 1
    fi
    if ! backup_file_manifest_aware "$f" "audio" 1; then
        log_error "  Failed to refresh backup baseline for $f"
        return 1
    fi
    if ! post_fp="$(ssm4567_bootsequence_fingerprint "$f")" || [ "$post_fp" != "$pre_fp" ]; then
        log_error "  $f changed during backup baseline refresh (backup already recorded; stale bootsequence_pkg_id cleared atomically)"
        return 1
    fi
    post_pkg="$(ssm4567_bootsequence_pkg_id "$f")" || post_pkg_rc=$?
    if [ "$post_pkg_rc" -ne "$cur_pkg_rc" ] || [ "$post_pkg" != "$cur_pkg" ]; then
        log_error "  Package ownership for $f changed during backup baseline refresh (${cur_pkg:-rc=$cur_pkg_rc} -> ${post_pkg:-rc=$post_pkg_rc}); not recording bootsequence_pkg_id (backup already recorded)"
        return 1
    fi
    if [ "$cur_pkg_rc" -eq 0 ] && [ -n "$cur_pkg" ]; then
        if ! ssm4567_bootsequence_manifest_set_pkg_id "$f" "$cur_pkg"; then
            log_error "  Failed to update bootsequence_pkg_id in manifest for $f (backup already recorded)"
            return 1
        fi
    elif [ "$cur_pkg_rc" -eq 1 ]; then
        log_warn "  No package currently owns $f; refreshed record left pre-provenance"
    else
        log_warn "  Cannot verify package ownership for $f (rc=$cur_pkg_rc); refreshed record left pre-provenance"
    fi
    return 0
}

avs_obsolete_override() {
    # Print legacy/new for the LAST explicit obsolete_card_names= setting in
    # the kernel cmdline or modprobe.d, or nothing if absent. Only the AVS
    # module (or an unprefixed cmdline setting) is considered; values are
    # case-insensitive. The kernel cmdline wins over modprobe.d, matching the
    # kernel's module-parameter precedence.
    local token val f line module rest found=""
    local -a tokens rest_tokens
    if [ -r "$AVS_CMDLINE_FILE" ]; then
        read -r -a tokens <<< "$(tr '\n' ' ' < "$AVS_CMDLINE_FILE" 2> /dev/null)"
        for token in "${tokens[@]}"; do
            case "$token" in
                obsolete_card_names=* | snd-soc-avs.obsolete_card_names=* | snd_soc_avs.obsolete_card_names=*)
                    val="${token#*=}"
                    val="$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')"
                    case "$val" in
                        1 | y | yes | on | true) found=legacy ;;
                        0 | n | no | off | false) found=new ;;
                    esac
                    ;;
            esac
        done
    fi
    if [ -n "$found" ]; then
        echo "$found"
        return 0
    fi
    for f in "$AVS_MODPROBE_DIR"/*.conf; do
        [ -f "$f" ] || continue
        while IFS= read -r line; do
            line="${line%%#*}"
            [[ "$line" =~ ^[[:space:]]*options[[:space:]]+([^[:space:]]+)[[:space:]]+(.*)$ ]] || continue
            module="${BASH_REMATCH[1]}"
            rest="${BASH_REMATCH[2]}"
            case "$module" in snd-soc-avs | snd_soc_avs) ;; *) continue ;; esac
            read -r -a rest_tokens <<< "$rest"
            for token in "${rest_tokens[@]}"; do
                case "$token" in
                    obsolete_card_names=*)
                        val="${token#*=}"
                        val="$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')"
                        case "$val" in
                            1 | y | yes | on | true) found=legacy ;;
                            0 | n | no | off | false) found=new ;;
                        esac
                        ;;
                esac
            done
        done < "$f"
    done
    if [ -n "$found" ]; then
        echo "$found"
    fi
    return 0
}

avs_numbering_mode() {
    # Print "legacy" for the pre-6.16 numbering (device 1/2 still valid) or
    # "new" for the 6.16+ renumbering (every AVS FE PCM is device 0).
    # Prefer the module parameter (also covers backports and
    # obsolete_card_names=1); fall back to the kernel release.
    local val rel major minor
    if [ -r "$AVS_OBSOLETE_PARAM" ]; then
        val="$(tr '[:upper:]' '[:lower:]' < "$AVS_OBSOLETE_PARAM" 2> /dev/null | tr -d '[:space:]' || true)"
        case "$val" in
            1 | y | yes | on | true)
                echo legacy
                return 0
                ;;
            0 | n | no | off | false)
                echo new
                return 0
                ;;
        esac
    fi
    # The module may not be loaded yet, so sysfs is unavailable. Honor an
    # explicit modprobe/cmdline override before falling back to the release.
    val="$(avs_obsolete_override)"
    if [ -n "$val" ]; then
        echo "$val"
        return 0
    fi
    rel="${AVS_KERNEL_RELEASE:-$(uname -r 2> /dev/null || true)}"
    major="${rel%%.*}"
    minor="${rel#*.}"
    minor="${minor%%.*}"
    case "$major" in '' | *[!0-9]*) major=0 ;; esac
    case "$minor" in '' | *[!0-9]*) minor=0 ;; esac
    if [ "$major" -gt 6 ] || { [ "$major" -eq 6 ] && [ "$minor" -ge 16 ]; }; then
        echo new
    else
        echo legacy
    fi
}

ucm_pcm_index_of() {
    # First stale index in a file, with the same right boundary as the guard.
    grep -oE "$UCM_STALE_INDEX_RE" "$1" 2> /dev/null \
        | head -n 1 | sed -E 's/.*,([12]).*/\1/' || true
}

avs_is_valid_card_id() {
    local LC_ALL=C
    [[ "${1:-}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]
}

avs_resolve_card_id() {
    # Pure-bash ALSA card identity resolver for Chell AVS roles. Matches by
    # exact driver name in /proc/asound/cards and cross-checks sysfs when
    # enabled (disabled when CROS_ASOUND_CARDS_FILE is explicitly set without
    # CROS_ASOUND_SYSFS_DIR so real host hardware never leaks into tests).
    # Roles: ssm4567 (avs_ssm4567), nau8825 (avs_nau8825), dmic (avs_dmic),
    #        hdmi (avs_hdaudio).
    # Return codes:
    #   0: unique, consistent match (prints validated card ID to stdout)
    #   1: confirmed absent
    #   2: cards file unreadable
    #   3: ambiguous, spoofed, inconsistent, or invalid card ID
    local LC_ALL=C role="${1:-}" expected_driver=""
    local cards_file="${CROS_ASOUND_CARDS_FILE:-$ASOUND_CARDS_FILE}"
    local sysfs_dir="" has_readlink=0
    local line="" idx="" cid="" drv="" short="" cid_lc="" short_uc=""
    local matched_count=0 matched_idx="" matched_id="" conflict=0
    local card_path="" s_idx="" s_id="" s_drv_link="" s_drv_target="" s_drv=""
    case "$role" in
        ssm4567) expected_driver="avs_ssm4567" ;;
        nau8825) expected_driver="avs_nau8825" ;;
        dmic) expected_driver="avs_dmic" ;;
        hdmi) expected_driver="avs_hdaudio" ;;
        *) return 3 ;;
    esac
    if [ -n "${CROS_ASOUND_SYSFS_DIR:-}" ]; then
        sysfs_dir="$CROS_ASOUND_SYSFS_DIR"
    elif [ -n "${CROS_ASOUND_SYSFS_DIR+x}" ]; then
        sysfs_dir=""
    elif [ -n "${CROS_ASOUND_CARDS_FILE:-}" ]; then
        sysfs_dir=""
    else
        sysfs_dir="$ASOUND_SYSFS_DIR"
    fi
    if [ ! -r "$cards_file" ] || [ -d "$cards_file" ]; then
        return 2
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*([0-9]+)[[:space:]]+\[([^][:space:]]+)[[:space:]]*\]:[[:space:]]*([^[:space:]]+)[[:space:]]*-[[:space:]]*(.*)$ ]]; then
            idx="${BASH_REMATCH[1]}"
            cid="${BASH_REMATCH[2]}"
            drv="${BASH_REMATCH[3]}"
            short="${BASH_REMATCH[4]}"
            if [ "$drv" = "$expected_driver" ]; then
                if ! avs_is_valid_card_id "$cid"; then
                    return 3
                fi
                matched_count=$((matched_count + 1))
                if [ "$matched_count" -gt 1 ]; then
                    return 3
                fi
                matched_idx="$idx"
                matched_id="$cid"
            elif [ "$role" = "ssm4567" ]; then
                cid_lc="${cid,,}"
                short_uc="${short^^}"
                if [[ "$cid_lc" == *ssm4567* ]] || [[ "$short_uc" == *SSM4567* ]]; then
                    conflict=1
                fi
            fi
        elif [[ "$line" =~ ^[[:space:]]*[0-9]+[[:space:]]+\[ ]] && [[ "$line" =~ (^|[^A-Za-z0-9_.-])${expected_driver}([^A-Za-z0-9_.-]|$) ]]; then
            conflict=1
        fi
    done < "$cards_file"
    if [ "$conflict" -ne 0 ]; then
        return 3
    fi
    if [ -n "$sysfs_dir" ] && [ -d "$sysfs_dir" ] && [ -r "$sysfs_dir" ] && [ -x "$sysfs_dir" ]; then
        command -v readlink > /dev/null 2>&1 && has_readlink=1
        if [ "$matched_count" -eq 1 ]; then
            if [ -r "$sysfs_dir/card${matched_idx}/id" ]; then
                s_id=""
                IFS= read -r s_id < "$sysfs_dir/card${matched_idx}/id" || true
                s_id="${s_id%$'\r'}"
                if [ "$s_id" != "$matched_id" ]; then
                    return 3
                fi
            fi
            s_drv_link="$sysfs_dir/card${matched_idx}/device/driver"
            if [ "$has_readlink" -eq 1 ] && { [ -L "$s_drv_link" ] || [ -e "$s_drv_link" ]; }; then
                s_drv_target="$(readlink -- "$s_drv_link" 2> /dev/null || true)"
                if [ -n "$s_drv_target" ]; then
                    s_drv_target="${s_drv_target%/}"
                    s_drv="${s_drv_target##*/}"
                    if [ -z "$s_drv" ] || [ "$s_drv" != "$expected_driver" ]; then
                        return 3
                    fi
                fi
            fi
        fi
        for card_path in "$sysfs_dir"/card[0-9]*; do
            [ -e "$card_path" ] || [ -L "$card_path" ] || continue
            s_idx="${card_path##*/card}"
            [[ "$s_idx" =~ ^[0-9]+$ ]] || continue
            s_drv_link="$card_path/device/driver"
            if [ "$has_readlink" -eq 1 ] && { [ -L "$s_drv_link" ] || [ -e "$s_drv_link" ]; }; then
                s_drv_target="$(readlink -- "$s_drv_link" 2> /dev/null || true)"
                if [ -n "$s_drv_target" ]; then
                    s_drv_target="${s_drv_target%/}"
                    s_drv="${s_drv_target##*/}"
                    if [ "$s_drv" = "$expected_driver" ]; then
                        if [ "$matched_count" -ne 1 ] || [ "$s_idx" != "$matched_idx" ]; then
                            return 3
                        fi
                        if [ -r "$card_path/id" ]; then
                            s_id=""
                            IFS= read -r s_id < "$card_path/id" || true
                            s_id="${s_id%$'\r'}"
                            if [ "$s_id" != "$matched_id" ]; then
                                return 3
                            fi
                        fi
                    fi
                fi
            fi
        done
    fi
    if [ "$matched_count" -eq 0 ]; then
        return 1
    fi
    printf '%s\n' "$matched_id"
    return 0
}

avs_ssm4567_label() {
    local cid="${1:-SSM4567}"
    if [ "$cid" = "SSM4567" ]; then
        printf '%s\n' "SSM4567"
    else
        printf 'SSM4567 (%s)\n' "$cid"
    fi
}

wpctl_as_real_user() {
    # $1 = 0 (interactive sudo) or 1 (non-interactive); remaining args go
    # to wpctl for the resolved real (login) user. Strict (A3): that
    # user is explicit — there is NO bare-wpctl fallback into the
    # invoker's (possibly root's, possibly empty) session. The user's
    # uid must resolve numerically via id -u and /run/user/<uid> must
    # exist (user root: euid 0 and /run/user/0); otherwise return 1
    # without touching any session, and callers must treat the empty
    # output as "no session". Only an EMPTY resolved user keeps the
    # legacy invoker-session behavior.
    local noninteractive="$1"
    shift
    local real_user real_uid me euid
    local sudo_args=()
    real_user="$(get_real_user 2> /dev/null || true)"
    me="$(id -un 2> /dev/null || true)"
    if [ -z "$real_user" ]; then
        timeout -k 1s 3s wpctl "$@" 2> /dev/null || return 1
        return 0
    fi
    if [ "$real_user" = "root" ]; then
        euid="$(id -u 2> /dev/null || true)"
        if [ "$euid" = "0" ] && [ -d "$CROS_RUNTIME_DIR_BASE/0" ]; then
            XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/0" timeout -k 1s 3s wpctl "$@" 2> /dev/null || return 1
            return 0
        fi
        return 1
    fi
    real_uid="$(id -u "$real_user" 2> /dev/null || true)"
    case "$real_uid" in
        '' | *[!0-9]*) return 1 ;;
    esac
    [ -d "$CROS_RUNTIME_DIR_BASE/$real_uid" ] || return 1
    if [ "$real_user" = "$me" ]; then
        XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$real_uid" timeout -k 1s 3s wpctl "$@" 2> /dev/null || return 1
    else
        [ "$noninteractive" = "1" ] && sudo_args=(-n)
        timeout -k 1s 3s sudo "${sudo_args[@]}" -u "$real_user" env XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$real_uid" wpctl "$@" 2> /dev/null || return 1
    fi
}

wpctl_set_default_for_user() {
    # $1=user $2=id — preserve wpctl's exit status so callers can react.
    # Strict (A3): for an explicit non-empty user there is NO bare-wpctl
    # fallback into the invoker's session (which silently pins root's
    # or the wrong user's default). The user's uid must resolve
    # numerically via id -u and /run/user/<uid> must exist (user root:
    # euid 0 and /run/user/0); otherwise return 1 without touching any
    # session. An empty user keeps the invoker-session behavior. The
    # sudo form uses `env VAR=...` (canonical) instead of
    # `sudo VAR=...`, which depends on the SETENV sudoers tag.
    local user="$1" id="$2" uid me euid
    me="$(id -un 2> /dev/null || true)"
    if [ -z "$user" ]; then
        wpctl set-default "$id" 2> /dev/null
        return $?
    fi
    uid="$(id -u "$user" 2> /dev/null || true)"
    case "$uid" in
        '' | *[!0-9]*) return 1 ;;
    esac
    if [ "$user" = "root" ]; then
        euid="$(id -u 2> /dev/null || true)"
        if [ "$euid" = "0" ] && [ -d "$CROS_RUNTIME_DIR_BASE/0" ]; then
            XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/0" wpctl set-default "$id" 2> /dev/null
            return $?
        fi
        return 1
    fi
    [ -d "$CROS_RUNTIME_DIR_BASE/$uid" ] || return 1
    if [ "$user" = "$me" ]; then
        XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" wpctl set-default "$id" 2> /dev/null
    else
        sudo -n -u "$user" env XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" wpctl set-default "$id" 2> /dev/null
    fi
}

wpctl_set_default() {
    # Preserve wpctl's exit status so the caller can report a failed pin.
    local id="$1"
    wpctl_set_default_for_user "$(get_real_user 2> /dev/null || true)" "$id"
}

wpctl_clear_default_for_user() {
    # $1=user — clear ONLY the Audio/Sink configured default:
    # `wpctl clear-default 0`. 0 is the Settings index printed by
    # `wpctl status` for Audio/Sink (1=Audio/Source, 2=Video/Source),
    # NOT a PipeWire node id — wpctl rejects node ids (out of range)
    # here. NEVER the bare no-arg form, which clears every kind.
    # No live node is consulted: the configured entry is removed by
    # index even if its sink no longer exists. Mirrors
    # wpctl_set_default_for_user's strict explicit-user rules.
    local user="$1" uid me euid
    me="$(id -un 2> /dev/null || true)"
    if [ -z "$user" ]; then
        wpctl clear-default 0 2> /dev/null
        return $?
    fi
    uid="$(id -u "$user" 2> /dev/null || true)"
    case "$uid" in
        '' | *[!0-9]*) return 1 ;;
    esac
    if [ "$user" = "root" ]; then
        euid="$(id -u 2> /dev/null || true)"
        if [ "$euid" = "0" ] && [ -d "$CROS_RUNTIME_DIR_BASE/0" ]; then
            XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/0" wpctl clear-default 0 2> /dev/null
            return $?
        fi
        return 1
    fi
    [ -d "$CROS_RUNTIME_DIR_BASE/$uid" ] || return 1
    if [ "$user" = "$me" ]; then
        XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" wpctl clear-default 0 2> /dev/null
    else
        sudo -n -u "$user" env XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" wpctl clear-default 0 2> /dev/null
    fi
}

wpctl_sinks_section() {
    # $1 = wpctl status output; print only the FIRST Sinks section:
    # from the Sinks: header until the next section header or EOF
    # (A2). This is the ONE section parser every wpctl capture helper
    # goes through; the old sed range ran to EOF when Sources: was
    # absent and let a *-marked source satisfy a sink query. Header
    # lines carry a tree prefix (" ├─ Sinks:"), stripped before
    # matching. A section header is a stripped line starting with a
    # bare word ("Video"/"Audio", no colon) or a "Word:" line
    # (Sources:/Devices:/Filters:/Streams:/Settings:/Video:/...):
    # either one ends the section PERMANENTLY once entered — a later
    # second Sinks: block is never re-entered (and a *-marked line
    # under a bare Video header can never masquerade as the default
    # sink).
    # Audio anchor (pre-entry): a Sinks: block is entered only after
    # a bare "Audio" top-level header, so a Video section printed
    # BEFORE Audio (its Sinks: included) is skipped and the Audio
    # Sinks: block that follows is the one resolved. A bare "Video"
    # (or any other top-level header) before entry sets saw_other
    # and voids saw_audio, so its Sinks: blocks are skipped until an
    # "Audio" header re-arms entry. Legacy fragment inputs with NO
    # top-level header before the first Sinks: (unit-test fixtures)
    # keep the old behaviour and enter that first Sinks: block.
    printf '%s\n' "$1" | awk '
        function stripped(line) {
            sub(/^[[:space:]│├└┌─|]+/, "", line)
            return line
        }
        {
            h = stripped($0)
            if (done) { next }
            if (!seen) {
                if (h ~ /^Audio[[:space:]]*$/) { saw_audio = 1; saw_other = 0; next }
                if (h ~ /^Sinks:/) {
                    if (saw_audio || !saw_other) { seen = 1; print }
                    next
                }
                if (h ~ /^[A-Za-z][A-Za-z0-9_-]*(:|$)/) { saw_other = 1; saw_audio = 0 }
                next
            }
            if (h ~ /^Sinks:/) { done = 1; next }
            if (h ~ /^[A-Za-z][A-Za-z0-9_-]*(:|$)/) { done = 1; next }
            print
        }'
}

wpctl_default_sink_line() {
    # $1 = wpctl status output; print the default-sink line of the
    # Sinks section with its tree prefix stripped (so the default
    # marker is anchored at the leading *), or nothing. Lines in the
    # section are not normalized here — only the returned line is.
    wpctl_sinks_section "$1" \
        | sed -E 's/^[[:space:]│├└┌─|]+//' \
        | grep -E '^\*' | head -n 1 || true
}

wpctl_sink_entries() {
    # $1 = `wpctl status -n` output; print "<id>\t<node.name>" for
    # EVERY sink entry in the FIRST Sinks section (the Audio sinks;
    # later Video Sinks sections are never entered — see
    # wpctl_sinks_section). Name parsing matches the old default-sink
    # helpers: tree prefix stripped, optional "*" marker, leading
    # "id." segment and trailing " [vol...]" bracket removed. Lines
    # without an anchored id segment (digits right after the optional
    # "*" + spaces, before the ".") are skipped, never mined for an
    # id from e.g. "[vol: 0.40]". Node names are the durable sink
    # identity across sessions (ids are per-session); callers must
    # resolve by EXACT name and refuse ambiguity (see
    # wpctl_unique_sink_id_for_name) — never by friendly description
    # or a stored session-scoped id.
    local line normalized bare candidate id
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        normalized="$(printf '%s' "$line" | sed -E 's/^[[:space:]│├└┌─|]+//')"
        [[ "$normalized" =~ ^(\*[[:space:]]*)?[0-9]+\. ]] || continue
        bare="$(printf '%s' "$normalized" | sed -E 's/^\*[[:space:]]*//')"
        candidate="$(printf '%s' "$bare" | sed -E 's/^[0-9]+\.[[:space:]]*//; s/[[:space:]]+\[vol:[^]]*\][[:space:]]*$//; s/[[:space:]]+$//')"
        id="$(printf '%s' "$bare" | sed -E 's/^([0-9]+)\..*/\1/')"
        case "$id" in
            '' | *[!0-9]*) ;;
            *)
                if [ -n "$candidate" ]; then
                    printf '%s\t%s\n' "$id" "$candidate"
                fi
                ;;
        esac
    done <<< "$(wpctl_sinks_section "$1")"
    return 0
}

wpctl_unique_sink_id_for_name() {
    # $1 = `wpctl status -n` output $2 = exact node.name; print the
    # sink id ONLY when exactly one Sinks entry carries that name.
    # rc 0 = unique (id printed); rc 1 = no match; rc 2 = ambiguous
    # (more than one match — pinning the first would be a guess).
    # Exact match only: a superstring sink (...-analog-stereo-surround
    # listed before ...-analog-stereo) never shadows the exact node.
    local entries eid ename count=0 found=""
    entries="$(wpctl_sink_entries "$1")"
    while IFS=$'\t' read -r eid ename; do
        [ -n "$eid" ] || continue
        if [ "$ename" = "$2" ]; then
            count=$((count + 1))
            found="$eid"
        fi
    done <<< "$entries"
    case "$count" in
        1)
            printf '%s\n' "$found"
            return 0
            ;;
        0) return 1 ;;
        *) return 2 ;;
    esac
}

wpctl_configured_parse() {
    # $1 = wpctl status output (plain or -n; the Settings section
    # lists node.name in both). Parse the PERSISTED configured
    # default policy — under "Settings" / "Default Configured
    # Devices:", the `Audio/Sink` entry's node.name — NOT the
    # *-marked effective sink in the Sinks section (automatic
    # priority selection has an effective sink but no configured
    # entry). Print line 1 = "configured" (with the node.name on
    # line 2) or "unset" (line 2 empty: Settings present, Default
    # Configured Devices present, no Audio/Sink entry). rc 1 =
    # UNAVAILABLE: empty/unparseable input, no Settings section, no
    # "Default Configured Devices:" subsection, an Audio/Sink entry
    # without a name, or contradictory Audio/Sink entries — callers
    # must treat that as "unknown", never as unset.
    local out rc=0
    out="$(printf '%s\n' "$1" | awk '
        function stripped(line) {
            sub(/^[[:space:]│├└┌─|]+/, "", line)
            return line
        }
        {
            h = stripped($0)
            if (done) { next }
            if (!in_settings) {
                if (h ~ /^Settings:?$/) { in_settings = 1; seen = 1 }
                next
            }
            # Inside Settings: the next top-level header (bare word
            # "Video"/"Audio"/... or a "Word:" line) ends the section
            # permanently. "Default Configured Devices:" contains
            # spaces, so it never matches this header pattern.
            if (h ~ /^[A-Za-z][A-Za-z0-9_-]*(:|$)/) { done = 1; next }
            if (h ~ /^Default Configured Devices:[[:space:]]*$/) {
                in_default = 1; seen_default = 1; next
            }
            if (in_default && h ~ /^(|\*[[:space:]]*)?([0-9]+\.)?[[:space:]]*Audio\/Sink([[:space:]]|$)/) {
                # Preserve the complete configured name, including spaces.
                name = h
                sub(/^(\*[[:space:]]*)?([0-9]+\.)?[[:space:]]*Audio\/Sink[[:space:]]*/, "", name)
                sub(/[[:space:]]+$/, "", name)
                if (name == "") { bad = 1; next }
                if (seen_sink && name != sink_name) { bad = 1; next }
                seen_sink = 1; sink_name = name
            }
        }
        END {
            if (!seen || !seen_default || bad) { exit 2 }
            if (seen_sink) {
                print "configured"; print sink_name
            } else {
                print "unset"; print ""
            }
        }')" || rc=$?
    [ "$rc" -eq 0 ] || return 1
    printf '%s\n' "$out"
}

capture_wpctl_configured() {
    # $1=user — read that user's `wpctl status` through the strict
    # helper and parse the configured Audio/Sink policy (see
    # wpctl_configured_parse). Prints the same two lines; rc 1 =
    # unavailable (session unreachable or output unparseable).
    local user="$1" status_out=""
    status_out="$(wpctl_status_for_user "$user" status)" || status_out=""
    [ -n "$status_out" ] || return 1
    wpctl_configured_parse "$status_out"
}

wpctl_wait_configured() {
    # Settings propagation can lag behind set/clear-default.
    local user="$1" desired="$2" attempt current
    for attempt in {1..10}; do
        if current="$(capture_wpctl_configured "$user")" && [ "$current" = "$desired" ]; then
            return 0
        fi
        if [ "$attempt" -lt 10 ]; then sleep 0.2; fi
    done
    return 1
}

wpctl_wait_ready_for_user() {
    # $1=user — bounded readiness poll after a PipeWire/WirePlumber
    # restart (up to 10 time-limited reads, 0.5s apart): return 0 as
    # soon as a status read is non-empty; rc 1 on timeout. Callers
    # PROCEED on timeout (guard the call with || true) — their
    # existing empty-status failure paths keep the sidecar for retry
    # instead of acting on a half-rebuilt graph.
    local user="$1" tries=0 out=""
    while [ "$tries" -lt 10 ]; do
        out="$(wpctl_status_for_user "$user" status)" || out=""
        [ -n "$out" ] && return 0
        tries=$((tries + 1))
        if [ "$tries" -lt 10 ]; then
            sleep 0.5
        fi
    done
    return 1
}

wpctl_status_for_user() {
    # $1=user; remaining args go to wpctl (e.g. status -n). Mirrors
    # wpctl_as_real_user but for an explicit user (sidecar owner).
    # Strict (A3): for an explicit non-empty user there is NO
    # bare-wpctl fallback into the invoker's session — the uid must
    # resolve numerically via id -u and /run/user/<uid> must exist
    # (root: euid 0 and /run/user/0), else return 1 (empty output)
    # without touching any session. An empty user keeps the
    # invoker-session behavior. Callers capturing output must guard
    # the assignment (`out="$(wpctl_status_for_user ...)" || out=""`)
    # so the refusal status cannot trip errexit.
    local user="$1"
    shift
    local uid me euid
    me="$(id -un 2> /dev/null || true)"
    if [ -z "$user" ]; then
        timeout -k 1s 3s wpctl "$@" 2> /dev/null || return 1
        return 0
    fi
    uid="$(id -u "$user" 2> /dev/null || true)"
    case "$uid" in
        '' | *[!0-9]*) return 1 ;;
    esac
    if [ "$user" = "root" ]; then
        euid="$(id -u 2> /dev/null || true)"
        if [ "$euid" = "0" ] && [ -d "$CROS_RUNTIME_DIR_BASE/0" ]; then
            XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/0" timeout -k 1s 3s wpctl "$@" 2> /dev/null || return 1
            return 0
        fi
        return 1
    fi
    [ -d "$CROS_RUNTIME_DIR_BASE/$uid" ] || return 1
    if [ "$user" = "$me" ]; then
        XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" timeout -k 1s 3s wpctl "$@" 2> /dev/null || return 1
    else
        timeout -k 1s 3s sudo -n -u "$user" env XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" wpctl "$@" 2> /dev/null || return 1
    fi
}

wpctl_default_sidecar() {
    # $1=user — sidecar holding that user's pre-install default sink id.
    printf '%s/wpctl-default-%s.txt' "$BACKUP_BASE_DIR" "$1"
}

manifest_record_was_existing() {
    # $1=target; print true/false/absent for the first matching
    # manifest record's was_existing field, or "corrupt" when the
    # manifest exists but cannot be parsed, carries malformed
    # records[].user/components in any record, the matched record
    # is missing was_existing, or its was_existing is not a bool.
    # Use the standard manifest reader for restricted files. The aware writer
    # remains the authoritative check before any mutation.
    manifest_python "$_MANIFEST_PY_HELPERS"'
import json, re, sys, os
mp, t = sys.argv[1], sys.argv[2]
try:
    kind, detail = manifest_state(mp)
    if kind == "unreadable":
        sys.exit(3)
    if kind == "corrupt":
        raise ValueError(detail)
    with open(mp) as f:
        d = json.load(f)
    records = d.get("records", [])
    if not isinstance(records, list):
        raise ValueError("records is not a list")
    # Mirror manifest_has_target validation (lib/backup.sh): a
    # malformed records[].user (non-string / non-regex; "" reads as
    # absent) or records[].components (non-list / non-string items)
    # in ANY record makes the manifest corrupt here too, not just on
    # the matched record.
    for r in records:
        if isinstance(r, dict) and "components" in r:
            comps = r["components"]
            if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                raise ValueError("\"components\" is not a list of non-empty strings")
        if isinstance(r, dict) and "user" in r:
            u = r["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"user\" is not a valid username")
except FileNotFoundError:
    print("absent")
    sys.exit(0)
except PermissionError:
    sys.exit(3)
except Exception:
    print("corrupt")
    sys.exit(0)
for r in records:
    if isinstance(r, dict) and isinstance(r.get("target"), str) and bool(r.get("target")) and bool(t) and not _path_unusable(t) and not _path_unusable(r["target"]) and _target_key_safe(t) is not None and _target_key_safe(r["target"]) == _target_key_safe(t):
        # A matched record missing was_existing — or carrying a
        # non-bool was_existing (string "false", null, ...) — cannot
        # prove whether the file pre-existed: fail closed as
        # corrupt (snapshot_asound_state aborts explicitly on
        # "corrupt" before the aware writer; uninstall pre-read
        # skips the alsactl reapply) instead of guessing false.
        if not isinstance(r.get("was_existing"), bool):
            print("corrupt")
            sys.exit(0)
        print("true" if r.get("was_existing") else "false")
        sys.exit(0)
print("absent")
' "$MANIFEST_FILE" "$1" 2> /dev/null || echo corrupt
}

manifest_has_audio_records() {
    # rc 0 = the manifest holds at least one audio-owned record;
    # rc 1 = none (including an absent manifest); rc 2 = corrupt.
    # Read-only companion to manifest_record_was_existing. Malformed
    # records[].user/components in ANY record is corrupt (rc 2),
    # mirroring manifest_has_target validation in lib/backup.sh.
    manifest_python "$_MANIFEST_PY_HELPERS"'
import json, re, sys
mp = sys.argv[1]
try:
    kind, detail = manifest_state(mp)
    if kind == "unreadable":
        sys.exit(3)
    if kind == "corrupt":
        raise ValueError(detail)
    with open(mp) as f:
        d = json.load(f)
    records = d.get("records", [])
    if not isinstance(records, list):
        raise ValueError("records is not a list")
    for r in records:
        if isinstance(r, dict) and "components" in r:
            comps = r["components"]
            if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                raise ValueError("\"components\" is not a list of non-empty strings")
        if isinstance(r, dict) and "user" in r:
            u = r["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"user\" is not a valid username")
except FileNotFoundError:
    sys.exit(1)
except PermissionError:
    sys.exit(3)
except Exception:
    sys.exit(2)
for r in records:
    if not isinstance(r, dict):
        continue
    comps = r.get("components")
    if r.get("component") == "audio" or (isinstance(comps, list) and "audio" in comps):
        sys.exit(0)
sys.exit(1)
' "$MANIFEST_FILE" 2> /dev/null
}

manifest_audio_override_owners() {
    manifest_python "$_MANIFEST_PY_HELPERS"'
import json, os, re, sys
try:
    kind, detail = manifest_state(sys.argv[1])
    if kind != "ok":
        sys.exit(3 if kind == "unreadable" else 2)
    with open(sys.argv[1]) as f:
        records = json.load(f).get("records", [])
    if not isinstance(records, list):
        sys.exit(2)
except PermissionError:
    sys.exit(3)
for rec in records:
    if not isinstance(rec, dict):
        continue
    user, target = rec.get("user"), rec.get("target")
    owners = rec.get("components") or [rec.get("component")]
    if (isinstance(user, str) and re.fullmatch(r"[a-z_][a-z0-9_-]*", user)
            and isinstance(owners, list) and owners and all(o == "audio" for o in owners)
            and rec.get("was_existing") is True and isinstance(target, str)
            and os.path.isabs(target)):
        # A present override can disappear before rollback. Include
        # every potential owner without probing private home directories.
        print(user)
' "$MANIFEST_FILE" 2> /dev/null
}

manifest_asound_pre_read() {
    # $1=target — like manifest_record_was_existing, but ALSO reports
    # whether the matched record(s) are attributable to audio (legacy
    # component=="audio" or "audio" in components[]), the attributable
    # records' removed flag, and whether an attributable record is
    # shared. Prints "<state> <attributable> <removed> <shared>":
    # state is true/false/absent/corrupt (same validation as
    # manifest_record_was_existing: unparsable manifest, malformed
    # records[].user/components in ANY record, or a matched record
    # with missing/non-bool was_existing is corrupt); attributable is
    # true/false, or "unknown" when corrupt. A record owned only by
    # another component (e.g. power) must NOT trigger an audio alsactl
    # reapply or the pending-reapply marker (#48). State is "true"
    # when any matched record has was_existing=true (conservative for
    # the marker decision). removed is derived from ATTRIBUTABLE
    # matched records only: "false" when ANY attributable record has
    # removed=false OR a non-bool removed (conservative suppress: a
    # non-bool removed cannot prove install removed the target, so it
    # reads exactly like removed=false for the alsactl decision — the
    # whole pre-read is NOT corrupt for this alone, was_existing
    # validation above remains authoritative for state); else "true"
    # when any attributable record has removed=true; else "absent"
    # when attributable records exist but none carries a removed
    # field, or when there is no attributable record at all (no
    # attributable removed value to report); "unknown" only when
    # corrupt. shared is true when any attributable record carries
    # more than one distinct owner in components[], or when more than
    # one attributable record matches the target; false otherwise,
    # "unknown" when corrupt. Read-only advisory pre-read.
    manifest_python "$_MANIFEST_PY_HELPERS"'
import json, re, sys, os
mp, t = sys.argv[1], sys.argv[2]
try:
    kind, detail = manifest_state(mp)
    if kind == "unreadable":
        sys.exit(3)
    if kind == "corrupt":
        raise ValueError(detail)
    with open(mp) as f:
        d = json.load(f)
    records = d.get("records", [])
    if not isinstance(records, list):
        raise ValueError("records is not a list")
    for r in records:
        if isinstance(r, dict) and "components" in r:
            comps = r["components"]
            if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                raise ValueError("\"components\" is not a list of non-empty strings")
        if isinstance(r, dict) and "user" in r:
            u = r["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"user\" is not a valid username")
except FileNotFoundError:
    print("absent false absent false")
    sys.exit(0)
except PermissionError:
    sys.exit(3)
except Exception:
    print("corrupt unknown unknown unknown")
    sys.exit(0)
matched = [r for r in records if isinstance(r, dict) and isinstance(r.get("target"), str) and bool(r.get("target")) and bool(t) and not _path_unusable(t) and not _path_unusable(r["target"]) and _target_key_safe(t) is not None and _target_key_safe(r["target"]) == _target_key_safe(t)]
if not matched:
    print("absent false absent false")
    sys.exit(0)
attributable_recs = []
state = "false"
for r in matched:
    if not isinstance(r.get("was_existing"), bool):
        print("corrupt unknown unknown unknown")
        sys.exit(0)
    if r.get("was_existing"):
        state = "true"
    comps = r.get("components")
    if r.get("component") == "audio" or (isinstance(comps, list) and "audio" in comps):
        attributable_recs.append(r)
attributable = bool(attributable_recs)
if not attributable_recs:
    removed = "absent"
elif any(r.get("removed") is False for r in attributable_recs):
    removed = "false"
elif any("removed" in r and not isinstance(r["removed"], bool) for r in attributable_recs):
    removed = "false"
elif any(r.get("removed") is True for r in attributable_recs):
    removed = "true"
else:
    removed = "absent"
shared = len(attributable_recs) > 1
for r in attributable_recs:
    comps = r.get("components")
    if isinstance(comps, list) and len(set(comps)) > 1:
        shared = True
print(state, "true" if attributable else "false", removed, "true" if shared else "false")
' "$MANIFEST_FILE" "$1" 2> /dev/null || echo "corrupt unknown unknown unknown"
}

manifest_asound_tolerant_evidence() {
    # $1=target — tolerant sibling of manifest_asound_pre_read for
    # the CORRUPT pre-read case only: answers just "is there an
    # audio-attributable asound record in this file, whatever else
    # is wrong with it". Deliberately ignores sibling
    # records[].user/components validation and was_existing typing
    # (the strict pre-reads fail closed on those, which must not
    # erase attributable evidence of an audio cycle). Read-only,
    # using the standard manifest reader. Prints three lines and an
    # optional fourth (file-only for an unusable mixer source):
    #   attributable: true | false | unknown (unknown when the file
    #     is unparsable, the top level is not a dict, or records is
    #     not a list; false when no attributable record matches)
    #   was_existing of the first attributable match:
    #     true | false | nonbool | absent
    #   backup_path of that match, or empty (kept on its own line so
    #     a path with spaces survives; newlines are flattened)
    # Attributable: component == "audio", or components is a list of
    # non-empty strings containing "audio".
    manifest_python "$_MANIFEST_PY_HELPERS"'
import json, sys, os
mp, t = sys.argv[1], sys.argv[2]
try:
    kind, detail = manifest_state(mp)
    if kind == "unreadable":
        sys.exit(3)
    if kind == "corrupt":
        raise ValueError(detail)
    with open(mp) as f:
        d = json.load(f)
    if not isinstance(d, dict):
        raise ValueError("top level is not a dict")
    records = d.get("records", [])
    if not isinstance(records, list):
        raise ValueError("records is not a list")
except FileNotFoundError:
    print("false")
    print("absent")
    print("")
    sys.exit(0)
except PermissionError:
    sys.exit(3)
except Exception:
    print("unknown")
    print("unknown")
    print("")
    sys.exit(0)
for r in records:
    if not isinstance(r, dict) or not isinstance(r.get("target"), str) or not r.get("target") or not t or _path_unusable(t) or _path_unusable(r["target"]) or _target_key_safe(t) is None or _target_key_safe(r["target"]) != _target_key_safe(t):
        continue
    comps = r.get("components")
    attributable = r.get("component") == "audio" or (
        isinstance(comps, list)
        and all(isinstance(c, str) and c for c in comps)
        and "audio" in comps
    )
    if not attributable:
        continue
    if "was_existing" not in r:
        was = "absent"
    elif isinstance(r.get("was_existing"), bool):
        was = "true" if r.get("was_existing") else "false"
    else:
        was = "nonbool"
    backup = r.get("backup_path")
    if not isinstance(backup, str):
        backup = ""
    file_only = False
    if backup and was != "false":
        # Only verified originals qualify for file-only rollback. Leave
        # missing or unsafe paths to the normal journal failure gate.
        try:
            candidate = verify_backup_snapshot(sys.argv[3], backup.rstrip("/") or "/")
            st = os.lstat(candidate)
            file_only = not stat.S_ISREG(st.st_mode) or not st.st_size
        except PermissionError:
            sys.exit(3)
        except OSError:
            pass
    elif not backup and was != "false":
        try:
            backup = next(iter(legacy_backup_candidates(sys.argv[3], r["target"])), "")
            if backup:
                st = os.lstat(backup)
                file_only = not stat.S_ISREG(st.st_mode) or not st.st_size
        except PermissionError:
            sys.exit(3)
        except FileNotFoundError:
            # Keep ownership evidence, but never replay a vanished source.
            backup = ""
        except OSError:
            sys.exit(2)
    print("true")
    print(was)
    print(backup.replace("\n", " "))
    print("file-only" if file_only else "")
    sys.exit(0)
print("false")
print("absent")
print("")
' "$MANIFEST_FILE" "$1" "$BACKUP_BASE_DIR" 2> /dev/null || printf 'unknown\nunknown\n\n'
}

# Set to 1 by snapshot_wpctl_default when THIS call wrote a new
# sidecar, with WPCTL_SIDECAR_PATH holding the ACTUAL sidecar path
# written (snapshot resolves an empty user via get_real_user/id -un,
# which step 4's $real_user may not reproduce). install_audio step 4
# uses both (via wpctl_discard_just_created_sidecar) to remove that
# just-written sidecar again when the pin fails, when no SSM4567
# sink is found, or when the restart is refused (compromise keeping
# the snapshot API stable for direct callers/tests: the sidecar is
# written atomically via temp+rename inside the snapshot, and those
# step-4 branches remove it; a pre-existing first-wins sidecar is
# never removed there). Early aborts at steps 1-2 deliberately KEEP
# a just-created sidecar (see install_audio).
WPCTL_SIDECAR_CREATED=0
WPCTL_SIDECAR_PATH=""
# Set by wpctl_discard_just_created_sidecar for the pin-skipped
# banners: DISCARDED=1 only after a successful rm of a sidecar this
# run created; DISCARD_FAILED=1 when that discard could not complete
# (the sidecar then remains and WILL restore at uninstall). Both are
# reset alongside CREATED (snapshot entry and install top).
WPCTL_SIDECAR_DISCARDED=0
WPCTL_SIDECAR_DISCARD_FAILED=0

# Classification globals set by parse_wpctl_sidecar (called directly,
# never in a command substitution, so they persist in the caller):
#   WPCTL_SIDECAR_STATE: configured | unset | legacy-named |
#                        legacy-idonly | malformed | unreadable
#   WPCTL_SIDECAR_NAME: configured/legacy node.name ("" otherwise)
#   WPCTL_SIDECAR_LEGACY_ID: numeric line 1 of a legacy v1 sidecar
#                        (diagnostic/manual-recovery text ONLY — a
#                        stored session-scoped id is never pinned)
WPCTL_SIDECAR_STATE=""
WPCTL_SIDECAR_NAME=""
WPCTL_SIDECAR_LEGACY_ID=""

parse_wpctl_sidecar() {
    # $1=sidecar path — read-only classification of a wpctl default
    # sidecar. v2 (written by this installer): line 1 is the captured
    # configured-default state ("configured" with the node.name on
    # line 2, or "unset" with line 2 empty), and there is NO line 3.
    # Legacy v1 (older installer): line 1 = session-scoped id,
    # line 2 = optional node name, line 3 = optional friendly
    # description. A legacy sidecar with a line-2 name resolves by
    # that name ONLY at restore (the line-3 description is ignored
    # entirely — two sinks can share one); a legacy sidecar without
    # a name is "legacy-idonly" and must fail closed at restore.
    # Anything else (unknown state keyword, "configured" without a
    # name, "unset" with a name, extra non-empty lines beyond the
    # format, empty file) is malformed.
    local file="$1" l1 l2 nlines raw
    local -a lines
    WPCTL_SIDECAR_STATE="unreadable"
    WPCTL_SIDECAR_NAME=""
    WPCTL_SIDECAR_LEGACY_ID=""
    # One checked read. Preserve trailing newlines through command
    # substitution and discard any partial output on an I/O failure.
    [ -f "$file" ] && [ ! -L "$file" ] || return 0
    raw="$(cat -- "$file" && printf .)" || return 0
    mapfile -t lines < <(printf '%s' "${raw%.}")
    nlines=${#lines[@]}
    l1="${lines[0]:-}"
    l2="${lines[1]:-}"
    WPCTL_SIDECAR_STATE="malformed"
    case "$l1" in
        configured)
            if [ "$nlines" -le 2 ] && [ -n "$l2" ]; then
                WPCTL_SIDECAR_STATE="configured"
                WPCTL_SIDECAR_NAME="$l2"
            fi
            ;;
        unset)
            if [ "$nlines" -eq 2 ] && [ -z "$l2" ]; then
                WPCTL_SIDECAR_STATE="unset"
            fi
            ;;
        *)
            if [[ "$l1" =~ ^[0-9]+$ ]] && [ "$nlines" -le 3 ]; then
                WPCTL_SIDECAR_LEGACY_ID="$l1"
                if [ -n "$l2" ]; then
                    WPCTL_SIDECAR_STATE="legacy-named"
                    WPCTL_SIDECAR_NAME="$l2"
                else
                    WPCTL_SIDECAR_STATE="legacy-idonly"
                fi
            fi
            ;;
    esac
    return 0
}

audio_sync_snapshot() {
    [ "${DRY_RUN:-0}" != 1 ] || return 0
    if ! sudo sync -- "$@" "$BACKUP_BASE_DIR"; then
        log_error "Published recovery data is visible but sync failed for $*. Verify the original before retrying."
        return 1
    fi
}

snapshot_wpctl_default() {
    # $1=captured configured-default state ("configured"|"unset")
    # $2=configured node.name (required, single-line, iff configured;
    # must be empty for unset) $3=owning user
    # The pre-install CONFIGURED wpctl default policy is session
    # state, not a deployed file, so it is kept in a sidecar next to
    # the backups rather than inventing a non-file manifest record
    # (#48). Sidecar v2 format: line 1 = state keyword, line 2 =
    # configured node.name (empty for unset); NO id line and NO
    # description line — restore resolves the name against the
    # then-current session, and an unset policy restores via
    # `wpctl clear-default 0` in the owner's session (the Audio/Sink
    # Settings index; never the bare form, and no live node need
    # exist). First snapshot wins: a reinstall
    # must not overwrite the pre-install configured policy (which
    # our first pin replaced) with the currently configured sink —
    # UNLESS the existing sidecar is valid but stale (the
    # manifest no longer holds any audio records, i.e. a previous
    # cycle was rolled back but this sidecar's restore was
    # deferred/failed). Retain unreadable or malformed baselines. A legacy v1 sidecar is a
    # valid existing snapshot for first-wins purposes (its restore
    # semantics are handled in restore_wpctl_default). An
    # unknown/inconsistent captured state is a CAPTURE FAILURE
    # (rc 1): install step 4 then skips the pin instead of pinning
    # blind with no snapshot to restore from. A write failure also
    # refuses (rc 1); the write is temp-file + rename in the backup
    # dir. The temp is chmod 0644 (not the mktemp-default 0600)
    # before the rename: the content (state/node name) is
    # non-secret, and the documented non-root ./setup.sh flow must
    # be able to READ the sudo-created sidecar back as the invoking
    # user — the first-wins classification above and the restore
    # reads below run unprivileged. 0644 also matches the manifest
    # readability design in lib/backup.sh (the manifest stays
    # readable by the invoking user; the sudo'd writers remain the
    # authoritative checks).
    local cap_state="$1" cap_name="${2:-}" user="${3:-}"
    WPCTL_SIDECAR_CREATED=0
    WPCTL_SIDECAR_PATH=""
    WPCTL_SIDECAR_DISCARDED=0
    WPCTL_SIDECAR_DISCARD_FAILED=0
    [ -n "$user" ] || user="$(get_real_user 2> /dev/null || true)"
    [ -n "$user" ] || user="$(id -un 2> /dev/null || true)"
    case "$cap_state" in
        configured)
            if [ -z "$cap_name" ] || [[ "$cap_name" == *$'\n'* || "$cap_name" == *$'\r'* ]]; then
                log_warn "Cannot snapshot wpctl configured default: state is 'configured' but the node name is empty or multi-line; no wpctl default snapshot taken."
                return 1
            fi
            ;;
        unset)
            if [ -n "$cap_name" ]; then
                log_warn "Cannot snapshot wpctl configured default: state is 'unset' but a node name ('$cap_name') was supplied; no wpctl default snapshot taken."
                return 1
            fi
            ;;
        *)
            log_warn "Cannot snapshot wpctl configured default: unknown captured state '${cap_state:-<empty>}' (expected 'configured' or 'unset'); no wpctl default snapshot taken."
            return 1
            ;;
    esac
    if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        log_warn "Cannot snapshot wpctl default for invalid user '$user'."
        return 1
    fi
    local sidecar tmpfile audio_rc=0
    sidecar="$(wpctl_default_sidecar "$user")"
    if [ -e "$sidecar" ] || [ -L "$sidecar" ]; then
        parse_wpctl_sidecar "$sidecar"
        if [ "$WPCTL_SIDECAR_STATE" = "malformed" ] || [ "$WPCTL_SIDECAR_STATE" = "unreadable" ]; then
            log_warn "Existing wpctl default sidecar $sidecar is $WPCTL_SIDECAR_STATE. Repair it before retrying. Keeping the snapshot and skipping the pin."
            return 1
        fi
        manifest_has_audio_records || audio_rc=$?
        if [ "$audio_rc" -ne 1 ]; then
            audio_sync_snapshot "$sidecar" || return 1
            log_info "Keeping first wpctl default snapshot: $sidecar"
            return 0
        fi
        log_warn "Existing wpctl default sidecar $sidecar is stale (manifest has no audio records); replacing it."
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ "$cap_state" = "configured" ]; then
            log_dryrun "Would snapshot wpctl configured default sink '$cap_name' for $user to $sidecar"
        else
            log_dryrun "Would snapshot wpctl configured default for $user as unset (no configured sink) to $sidecar"
        fi
        return 0
    fi
    backup_prepare_store || return 1
    tmpfile="$(sudo mktemp "$BACKUP_BASE_DIR/.wpctl-default-XXXXXX" 2> /dev/null || true)"
    [ -n "$tmpfile" ] || return 1
    if ! sudo chmod 0644 "$tmpfile" 2> /dev/null; then
        sudo rm -f "$tmpfile" 2> /dev/null || true
        return 1
    fi
    if ! {
        printf '%s\n' "$cap_state"
        printf '%s\n' "$cap_name"
    } | sudo tee "$tmpfile" > /dev/null; then
        sudo rm -f "$tmpfile" 2> /dev/null || true
        return 1
    fi
    if [ "$audio_rc" = 1 ]; then
        sudo mv -T "$tmpfile" "$sidecar" || {
            sudo rm -f "$tmpfile"
            return 1
        }
    elif sudo ln -T "$tmpfile" "$sidecar"; then
        sudo rm -f "$tmpfile" || true
    else
        sudo rm -f "$tmpfile" 2> /dev/null || true
        return 1
    fi
    audio_sync_snapshot "$sidecar" || return 1
    WPCTL_SIDECAR_CREATED=1
    WPCTL_SIDECAR_PATH="$sidecar"
}

wpctl_discard_just_created_sidecar() {
    # $1 = short reason the pin did not happen (e.g. "pin failed",
    # "SSM4567 sink not found", "restart refused or unavailable").
    # Remove ONLY a sidecar written by THIS install run
    # (WPCTL_SIDECAR_CREATED=1, path in WPCTL_SIDECAR_PATH): when the
    # pin never happens on a completed install, the final "uninstall
    # will not restore a previous default" banner must be TRUE, so
    # the just-captured snapshot must not linger as a restore trap
    # (a later uninstall would otherwise restore over a default this
    # run never replaced). A pre-existing first-wins sidecar is
    # never removed here. Checked rm: on failure warn that it may
    # still restore at uninstall and should be removed manually.
    # Best-effort: always returns 0 so discarding cannot abort an
    # otherwise complete install under errexit.
    local reason="${1:-the SSM4567 pin did not happen}" sidecar_path=""
    if [ "${WPCTL_SIDECAR_CREATED:-0}" != "1" ]; then
        WPCTL_SIDECAR_DISCARDED=0
        return 0
    fi
    sidecar_path="${WPCTL_SIDECAR_PATH:-}"
    if [ -z "$sidecar_path" ]; then
        WPCTL_SIDECAR_DISCARDED=0
        WPCTL_SIDECAR_DISCARD_FAILED=1
        log_warn "Could not remove the just-snapshotted wpctl default sidecar (<unknown path>) ($reason); it may restore at uninstall; remove it manually."
        return 0
    fi
    if ! sudo rm -f "$sidecar_path" 2> /dev/null; then
        WPCTL_SIDECAR_DISCARDED=0
        WPCTL_SIDECAR_DISCARD_FAILED=1
        log_warn "Could not remove the just-snapshotted wpctl default sidecar $sidecar_path ($reason); it remains, may restore at uninstall, and should be removed manually."
        return 0
    fi
    WPCTL_SIDECAR_DISCARDED=1
    WPCTL_SIDECAR_DISCARD_FAILED=0
    log_info "Removed the just-snapshotted wpctl default sidecar $sidecar_path ($reason); uninstall will not restore a previous default for this run."
    return 0
}

wpctl_pin_skipped_banner_text() {
    # $1 = banner kind ("empty" for the empty-sinks warning,
    # otherwise the final banner); $2 = real user, used only to
    # derive the candidate sidecar path when WPCTL_SIDECAR_PATH is
    # empty (no sidecar written this run). Prints the pin-skipped
    # warning truthfully for the state at call time: a discarded
    # sidecar (WPCTL_SIDECAR_DISCARDED=1) or no candidate sidecar at
    # all means uninstall will not restore a previous default for
    # this run; any other still-present candidate (a pre-existing
    # first-wins sidecar the discard never touched, or a just-created
    # sidecar whose discard rm failed) WILL restore at uninstall, so
    # the banner says that instead.
    local kind="${1:-final}" candidate=""
    if [ -n "${WPCTL_SIDECAR_PATH:-}" ]; then
        candidate="$WPCTL_SIDECAR_PATH"
    else
        candidate="$(wpctl_default_sidecar "${2:-}")"
    fi
    # A recorded discard failure overrides DISCARDED in the
    # (otherwise inconsistent) both-set state; the existence test
    # still gates the variant on the file actually being present
    # (a failed discard leaves it in place).
    if { [ "${WPCTL_SIDECAR_DISCARDED:-0}" != "1" ] || [ "${WPCTL_SIDECAR_DISCARD_FAILED:-0}" = "1" ]; } && [ -e "$candidate" ]; then
        case "$kind" in
            empty)
                printf '%s\n' "No default sink captured (session may be unavailable or no default set); SSM4567 pin skipped — an earlier captured default remains and uninstall will restore it."
                ;;
            *)
                printf '%s\n' "SSM4567 was not pinned this run; a previously captured default sidecar remains ($candidate) and uninstall will restore it."
                ;;
        esac
    else
        case "$kind" in
            empty)
                printf '%s\n' "No default sink captured (session may be unavailable or no default set); SSM4567 pin skipped — uninstall will not restore a previous default."
                ;;
            *)
                printf '%s\n' "SSM4567 default sink was not pinned this run (see warnings above); uninstall will not restore a previous default for this run."
                ;;
        esac
    fi
    return 0
}

wpctl_log_sidecar_retained_for_rollback() {
    # Early-abort paths only (install steps 1-2, before the final
    # pin-skipped banner exists): the just-captured sidecar is kept
    # deliberately, because the install is partially applied and IS
    # the captured pre-install policy a --uninstall rollback should
    # restore. Log that retention honestly (the aborting rc=1 path
    # prints no "will not restore" banner).
    if [ "${WPCTL_SIDECAR_CREATED:-0}" = "1" ] && [ -n "${WPCTL_SIDECAR_PATH:-}" ]; then
        log_info "Previous configured default was captured to $WPCTL_SIDECAR_PATH; uninstall will restore it."
    fi
    return 0
}

restore_wpctl_default() {
    # Restore the pre-install CONFIGURED wpctl default policy from
    # each sidecar as its owning user, by node.name only:
    #   configured / legacy-named: if not already configured,
    #     resolve the captured node.name
    #     against the live `status -n` Sinks section; pin ONLY on a
    #     unique exact match. Unresolvable or ambiguous (duplicate
    #     node.name) fails closed: NO pin (never a stored id, never a
    #     friendly description), sidecar KEPT, rc 1.
    #   unset: if the current configured policy is already unset,
    #     succeed; if a sink is currently configured, clear ONLY the
    #     Audio/Sink configured entry with `wpctl clear-default 0`
    #     in the owner's session (the Settings index, NOT a node id;
    #     never the bare form that clears sources/video too). No
    #     live-sink resolution: the entry is removed by index even
    #     if its sink is gone or its name is duplicated.
    #     Unavailable/unparseable current Settings fails closed,
    #     sidecar kept, rc 1.
    #   legacy-idonly (v1 sidecar without a line-2 name): fail
    #     closed with manual-recovery instructions; the stored
    #     session-scoped id is NEVER pinned (it may now belong to a
    #     different node). Sidecar kept, rc 1.
    # Only remove snapshots after verifying the configured policy.
    local sidecar base user rc=0 live_status resolved_id res_rc
    local state prior_name cur_out cur_name why desired
    for sidecar in "$BACKUP_BASE_DIR"/wpctl-default-*.txt; do
        [ -e "$sidecar" ] || [ -L "$sidecar" ] || continue
        base="$(basename "$sidecar")"
        user="${base#wpctl-default-}"
        user="${user%.txt}"
        parse_wpctl_sidecar "$sidecar"
        state="$WPCTL_SIDECAR_STATE"
        prior_name="$WPCTL_SIDECAR_NAME"
        if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then state=malformed; fi
        if [ "$state" = "malformed" ] || [ "$state" = "unreadable" ]; then
            log_warn "Keeping $state wpctl default sidecar $sidecar for manual recovery. Repair it and retry --uninstall."
            if [ "${DRY_RUN:-0}" != "1" ]; then rc=1; fi
            continue
        fi
        if [ "$state" = "legacy-idonly" ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would fail to restore wpctl configured default for $user: legacy sidecar $sidecar holds only a pre-install session-scoped id (no node name); the stored id is never pinned; sidecar would be kept for manual recovery"
            else
                log_warn "Cannot restore wpctl configured default for $user automatically: sidecar $sidecar is a legacy name-less snapshot holding only the pre-install session-scoped id ${WPCTL_SIDECAR_LEGACY_ID:-<unknown>} from an old session; that id may now belong to a different node and is never pinned. Set the desired default manually (wpctl set-default <live-node-id> to pin a sink, or wpctl clear-default 0 to clear the configured Audio/Sink default), then remove $sidecar. Sidecar kept for manual recovery."
                rc=1
            fi
            continue
        fi
        # A later retry may change the policy when it restarts this session.
        # Keep this owner's snapshot until the restart obligation clears.
        local pending_restart="$BACKUP_BASE_DIR/audio-restart-$user.pending"
        if [ "${DRY_RUN:-0}" != 1 ] && ! path_absent "$pending_restart"; then
            if validate_restart_marker "$pending_restart"; then
                log_warn "Deferring wpctl policy restore for $user until the pending session restart completes. Keeping $sidecar for retry."
            fi
            rc=1
            continue
        fi
        # Bounded readiness poll (after the uninstall restart above;
        # read-only, also in dry-run so the preview is accurate):
        # proceed on timeout — the empty-status resolutions below
        # fail closed and keep the sidecar. The strict status helper
        # returns 1 with empty output when the owner's session is
        # unreachable — guarded so errexit cannot trip on refusal.
        wpctl_wait_ready_for_user "$user" || true
        desired="unset"
        if [ "$state" != "unset" ]; then desired=$'configured\n'"$prior_name"; fi
        cur_out="$(capture_wpctl_configured "$user")" || cur_out=""
        if [ -z "$cur_out" ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would fail to restore wpctl configured default for $user: could not determine the current configured default; sidecar would be kept for retry"
            else
                log_warn "Cannot restore wpctl configured default for $user: could not determine the current configured default (session unavailable or unparseable Settings); sidecar kept for retry/manual recovery."
                rc=1
            fi
            continue
        fi
        if [ "$cur_out" = "$desired" ]; then
            # Settings retain the configured name even when a USB or
            # Bluetooth sink is offline. A cleanup retry needs no node.
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would restore wpctl configured default for $user (already ${prior_name:-unset}); sidecar would be removed"
                continue
            fi
            log_info "wpctl configured default for $user is already ${prior_name:-unset}."
        elif [ "$state" = "unset" ]; then
            cur_name="${cur_out#*$'\n'}"
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would clear wpctl configured Audio/Sink default for $user (currently '$cur_name') via clear-default 0"
                continue
            fi
            if ! wpctl_clear_default_for_user "$user"; then
                log_warn "Could not clear wpctl configured Audio/Sink default for $user (currently '$cur_name'); sidecar kept for retry."
                rc=1
                continue
            fi
        else
            live_status="$(wpctl_status_for_user "$user" status -n)" || live_status=""
            res_rc=0
            resolved_id="$(wpctl_unique_sink_id_for_name "$live_status" "$prior_name")" || res_rc=$?
            if [ "$res_rc" -ne 0 ]; then
                why="no longer present in the session"
                if [ "$res_rc" -eq 2 ]; then why="is ambiguous (multiple sinks share the node name)"; fi
                if [ "${DRY_RUN:-0}" = "1" ]; then
                    log_dryrun "Would fail to restore wpctl configured default for $user: configured sink '$prior_name' $why; sidecar would be kept for retry"
                else
                    log_warn "Cannot restore wpctl configured default for $user: configured sink '$prior_name' $why; sidecar kept for retry/manual recovery."
                    rc=1
                fi
                continue
            fi
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would set configured default to $prior_name for $user"
                continue
            fi
            if ! wpctl_set_default_for_user "$user" "$resolved_id"; then
                log_warn "Could not restore wpctl configured default sink $resolved_id ('$prior_name') for $user; sidecar kept for retry."
                rc=1
                continue
            fi
        fi
        if [ "$cur_out" != "$desired" ]; then
            if ! wpctl_wait_configured "$user" "$desired"; then
                log_warn "Could not verify wpctl configured default '${prior_name:-unset}' for $user; sidecar kept for retry."
                rc=1
                continue
            fi
            log_success "Restored wpctl configured default '${prior_name:-unset}' for $user."
        fi
        if ! sudo rm -f "$sidecar" 2> /dev/null; then
            log_warn "Restored wpctl configured default for $user but could not remove sidecar $sidecar; retry --uninstall."
            rc=1
        fi
    done
    return "$rc"
}

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i      Fix UCM/mixer/WirePlumber for Chell AVS (default)"
    echo "  --check, -c        Check audio driver and hardware status"
    echo "  --uninstall, -u    Rollback audio changes via manifest"
    echo "  --dry-run, -n      Preview changes without modifying the system"
    echo "  --allow-unverified Allow mutation on unverified (non-Chell) hardware (env: CROS_ENABLEMENT_ALLOW_UNVERIFIED=1)"
    echo "  --help, -h         Show this help message"
    echo ""
    echo "Rollback / Uninstall (--uninstall):"
    echo "  Restores audio changes tracked in the manifest: system WirePlumber/UCM"
    echo "  configs (files co-owned with other components, e.g."
    echo "  50-disable-suspend.conf shared with power, are only released by this"
    echo "  uninstall and left in place), the invoking (real) user's removed legacy"
    echo "  WirePlumber overrides (~/.config/wireplumber/wireplumber.conf.d or the"
    echo "  \$XDG_CONFIG_HOME equivalent; \$XDG_CONFIG_HOME is honored only when"
    echo "  queryable from the real user's session and inside their home. An"
    echo "  uncertain lookup skips migration. Uninstall restores by the record's"
    echo "  owner), BOTH pre-install ALSA states captured before install"
    echo "  changes anything: the persisted /var/lib/alsa/asound.state baseline"
    echo "  (or its recorded absence, so uninstall removes the alsactl-created"
    echo "  file) AND the live mixer controls (best-effort alsactl store; if"
    echo "  live capture fails, that outcome is recorded for the install cycle,"
    echo "  only the persisted baseline is restored on uninstall (post-install"
    echo "  controls are never recaptured or applied), and live controls never"
    echo "  saved and not captured cannot be"
    echo "  recovered; when the original live capture was unavailable and no"
    echo "  persisted baseline exists either, uninstall warns that there is no"
    echo "  original ALSA baseline to reapply and leaves the live mixer unchanged"
    echo "  until reboot/login; live reload uses alsactl -I, no init fallback: a failed"
    echo "  reload is reported and stays pending -- re-running --uninstall"
    echo "  retries it once the deferred rollback can complete; if the pending"
    echo "  reapply marker cannot be persisted, uninstall aborts BEFORE rollback"
    echo "  (records intact) -- fix backup-directory permissions and re-run; if the"
    echo "  manifest is corrupt and ALSA ownership cannot be proven, the mixer is"
    echo "  left untouched -- repair the manifest and re-run), and the"
    echo "  previous wpctl CONFIGURED default policy (the persisted WirePlumber"
    echo "  Audio/Sink selection captured before install changes, NOT the"
    echo "  effective sink automatic priority selection picked). An already"
    echo "  matching policy succeeds even offline. Changing it requires a"
    echo "  unique sink by node name and a verified policy read-back. A"
    echo "  captured unset policy clears install's pin with"
    echo "  \`wpctl clear-default 0\` (the Audio/Sink Settings index —"
    echo "  sources/video untouched, and the currently configured sink"
    echo "  need not still exist). A failed policy read-back retains the snapshot"
    echo "  for retry/manual recovery. Legacy named snapshots restore by name"
    echo "  only; id-only ones fail closed (their stored session-scoped id is"
    echo "  never pinned; kept for manual recovery). Friendly descriptions are"
    echo "  never used as identity. Only the"
    echo "  invoking user's home is migrated at install; uninstall restores"
    echo "  tracked legacy records by their recorded owner (whoever runs it);"
    echo "  untracked files of other users are not touched. Install commits"
    echo "  removed=false together with the baseline backup before removing a legacy"
    echo "  override (true only after verified removal). Even after a confirmed"
    echo "  removal, uninstall preserves a recreated override. It checks the current"
    echo "  file: a present file is preserved (including later edits) instead of"
    echo "  overwriting it with the recorded backup, an absent file is restored"
    echo "  from the backup (or dropped when it never pre-existed), and an absent"
    echo "  file with no usable backup fails with the record kept for recovery."
    echo "  If the configured default could not be captured (no active PipeWire"
    echo "  session at install), the SSM4567 pin is skipped entirely and"
    echo "  uninstall will not change the default sink on account of that run"
    echo "  (an earlier captured default may still be restored). If a change is needed"
    echo "  and the previous sink is missing or ambiguous, that step"
    echo "  fails, the current default is left unchanged, and the snapshot is"
    echo "  kept; re-run uninstall after login if the wpctl restore was deferred."
    echo "  Before the wpctl restore, PipeWire/WirePlumber is restarted in each"
    echo "  sidecar or restored override owner's session (invalid names skipped with a"
    echo "  warning; the invoking user's session is also restarted -- once -- when"
    echo "  audio manifest records roll back)."
    echo "  Recorded backups live under the backup directory"
    echo "  (/var/backups/cros-enablement by default; override:"
    echo "  CROS_ENABLEMENT_BACKUP_DIR -- must match the value used at install, or"
    echo "  recorded paths are rejected); if backups were moved/deleted, the"
    echo "  affected records fail loudly and are kept for manual recovery --"
    echo "  uninstall does not silently succeed for them. The backup store itself"
    echo "  stays admin/root-controlled; restored files keep their original"
    echo "  owner/group, and parents recreated during restore get the recorded"
    echo "  ancestor uid/gid/mode (legacy records without that metadata fall back"
    echo "  to the backup counterpart's owner)."
}

# ---- AVS preflight helpers (independent of lib/syscheck) ----
check_avs_modules_local() {
    local mods=(snd_soc_avs snd_soc_avs_ssm4567 snd_soc_avs_nau8825 snd_soc_avs_dmic snd_soc_avs_hdaudio)
    local missing=0
    for m in "${mods[@]}"; do
        if lsmod | grep -q "$m"; then
            log_success "  Module loaded: $m"
        else
            log_warn "  Module NOT loaded: $m"
            missing=1
        fi
    done
    return $missing
}

check_avs_firmware_local() {
    local fw
    fw=$(ls /lib/firmware/intel/avs/*.bin* /lib/firmware/intel/avs/skl/*.bin* 2> /dev/null | head -n1 || true)
    if [ -n "$fw" ]; then
        log_success "  AVS firmware present: $(ls /lib/firmware/intel/avs/ 2> /dev/null | tr '\n' ' ' | cut -c1-120)"
        return 0
    else
        log_warn "  AVS firmware not found in /lib/firmware/intel/avs/ (install linux-firmware)"
        return 1
    fi
}

check_audio_status() {
    log_section "HP Chromebook 13 G1 (Chell) AVS Audio Status"
    check_dmi_board || true
    log_info "AVS Kernel Modules:"
    check_avs_modules_local || true
    log_info "AVS Firmware:"
    check_avs_firmware_local || true

    log_info "ALSA Sound Cards:"
    local cards
    if command -v aplay > /dev/null 2>&1; then
        cards="$(LC_ALL=C aplay -l 2> /dev/null | grep -E "^card [0-9]+:" || true)"
        if [ -n "$cards" ]; then
            while IFS= read -r line; do log_info "  $line"; done <<< "$cards"
        else
            log_warn "  No playback sound cards detected."
        fi
    fi
    if command -v arecord > /dev/null 2>&1; then
        cards="$(LC_ALL=C arecord -l 2> /dev/null | grep -E "^card [0-9]+:" || true)"
        if [ -n "$cards" ]; then
            while IFS= read -r line; do log_info "  $line"; done <<< "$cards"
        else
            log_warn "  No capture sound cards detected."
        fi
    fi

    log_info "UCM Fallback Symlinks ($UCM_DST/conf.d):"
    local checks=(
        "avs_ssm4567/AVS I2S SSM4567.conf"
        "avs_ssm4567/avs_ssm4567.conf"
        "avs_nau8825/AVS I2S NAU8825.conf"
        "avs_nau8825/avs_nau8825.conf"
        "avs_dmic/AVS DMIC.conf"
        "avs_dmic/avs_dmic.conf"
        "avs_hdaudio/AVS HDMI.conf"
        "avs_hdaudio/avs_hdaudio.conf"
    )
    local miss=0
    for rel in "${checks[@]}"; do
        if [ -e "$UCM_DST/conf.d/$rel" ]; then
            log_success "  Found: conf.d/$rel -> $(readlink "$UCM_DST/conf.d/$rel" 2> /dev/null || echo file)"
        else
            log_warn "  Missing: conf.d/$rel"
            miss=1
        fi
    done

    log_info "UCM PCM Index:"
    check_ucm_pcm_index || miss=1
    log_info "SSM4567 BootSequence:"
    check_ucm_ssm4567_bootsequence || miss=1

    log_info "ALSA Mixers (using ALSA IDs - card numbers are dynamic):"
    local role="" id="" resolve_rc=0
    if command -v amixer > /dev/null 2>&1; then
        for role in ssm4567 nau8825 dmic hdmi; do
            id=""
            resolve_rc=0
            id="$(avs_resolve_card_id "$role")" || resolve_rc=$?
            case "$resolve_rc" in
                0)
                    if LC_ALL=C amixer -c"$id" info > /dev/null 2>&1; then
                        log_info "  Card $id: $(LC_ALL=C amixer -c"$id" info 2> /dev/null | head -n1) - $(LC_ALL=C amixer -c"$id" scontrols 2> /dev/null | head -n 3 | tr '\n' ';')"
                    else
                        log_warn "  Card $id ($role) detected, but 'amixer -c$id info' failed"
                    fi
                    ;;
                1) ;;
                2) log_warn "  Cannot read ALSA card table for role $role" ;;
                *) log_warn "  Ambiguous or inconsistent ALSA card identity for role $role" ;;
            esac
        done
    fi
    local live_level="" live_msg=""
    while IFS= read -r live_level && IFS= read -r live_msg; do
        case "$live_level" in
            ok) log_success "  $live_msg" ;;
            info) log_info "  $live_msg" ;;
            *) log_warn "  $live_msg" ;;
        esac
    done < <(ssm4567_live_mixer_report)

    log_info "WirePlumber Configs:"
    local wp_suspend_conf="$WP_DST/50-disable-suspend.conf"
    if [ "$WP_DST" = "${_WP_DST_AT_SOURCE:-}" ]; then
        wp_suspend_conf="$CHELL_SHARED_WP_SUSPEND_TARGET"
    fi
    for f in "$WP_DST/50-avs-chell.conf" "$wp_suspend_conf"; do
        if [ -f "$f" ]; then log_success "  Found: $f"; else log_warn "  Missing: $f"; fi
    done

    if command -v wpctl > /dev/null 2>&1; then
        # Same root-session pitfall as install verification: prefer the real
        # user's session. Node names (wpctl status -n) are authoritative;
        # descriptions are only a fallback because the WirePlumber config
        # that adds "(SSM4567)" may not be loaded yet.
        local _wp_check _wp_names _sink_section
        _wp_check="$(wpctl_as_real_user 1 status)" || _wp_check=""
        _wp_names="$(wpctl_as_real_user 1 status -n)" || _wp_names=""
        log_info "PipeWire Sinks/Sources:"
        if [ -n "$_wp_check" ]; then
            printf '%s\n' "$_wp_check" | sed -n '/Audio/,/Video/{/^Video/d;p}' | head -n 40 | while IFS= read -r line; do log_info "  $line"; done
        fi
        _sink_section=""
        if [ -n "$_wp_names" ]; then
            _sink_section="$(wpctl_sinks_section "$_wp_names")"
        fi
        if [ -z "$_sink_section" ] && [ -n "$_wp_check" ]; then
            _sink_section="$(wpctl_sinks_section "$_wp_check")"
        fi
        if printf '%s\n' "$_sink_section" | grep -qi "ssm4567"; then
            log_success "  PipeWire Speaker sink (SSM4567) active"
        elif [ -n "$_sink_section" ]; then
            log_warn "  Speaker sink (SSM4567) not found - check UCM/WirePlumber"
        else
            log_warn "  Cannot read the PipeWire Sinks section - check PipeWire/WirePlumber"
        fi
    fi

    if command -v alsaucm > /dev/null 2>&1; then
        log_info "UCM verb check (using ALSA IDs):"
        local ucm_role="" card="" ucm_rc=0
        for ucm_role in ssm4567 nau8825 hdmi dmic; do
            card=""
            ucm_rc=0
            card="$(avs_resolve_card_id "$ucm_role")" || ucm_rc=$?
            case "$ucm_rc" in
                0)
                    if alsaucm -c "hw:$card" dump text 2>&1 | grep -q "Verb.HiFi"; then
                        log_success "  hw:$card Verb.HiFi OK"
                    else
                        log_warn "  hw:$card Verb.HiFi missing (UCM not loaded)"
                    fi
                    ;;
                1) log_warn "  AVS role $ucm_role not present (no card for Verb.HiFi check)" ;;
                2) log_warn "  Cannot read ALSA card table for role $ucm_role (Verb.HiFi check skipped)" ;;
                *) log_warn "  Ambiguous or inconsistent ALSA card identity for role $ucm_role (Verb.HiFi check skipped)" ;;
            esac
        done
    fi
    return $miss
}

restart_pw_for_user() {
    # $1=user — restart PipeWire/WirePlumber in that user's session.
    # Returns 0 on success, 1 when the restart was attempted and failed,
    # 2 when the username cannot be resolved or this process cannot act
    # as root, and 3 when a resolved user's runtime directory is absent
    # (verified no live user session). Refusals never fall back into the
    # invoker's session (strict, like wpctl_status_for_user).
    # An EMPTY user keeps the legacy invoker-session behavior: a bare
    # `systemctl --user restart pipewire wireplumber` in the caller's
    # own session. The sudo form uses `env VAR=...` (canonical)
    # instead of `sudo VAR=...`, which depends on the SETENV sudoers
    # tag; it is non-interactive (-n) because callers are
    # best-effort. NOTE: deliberately does NOT use get_real_user_uid
    # (lib/distro.sh): that helper falls back to a literal 1000 on
    # failure, which could restart the WRONG user's session.
    local user="${1:-}" uid me euid rc
    # Attempt failures are NORMALISED to rc=1 below (any non-zero
    # systemctl/sudo status); rc=2 is only for a refusal (no attempt).
    if [ -z "$user" ]; then
        rc=0
        systemctl --user restart pipewire wireplumber 2> /dev/null || rc=$?
        [ "$rc" -eq 0 ] && return 0
        return 1
    fi
    uid="$(id -u "$user" 2> /dev/null || true)"
    case "$uid" in
        '' | *[!0-9]*) return 2 ;;
    esac
    if [ "$user" = "root" ]; then
        euid="$(id -u 2> /dev/null || true)"
        if [ "$euid" != "0" ]; then return 2; fi
        if [ -d "$CROS_RUNTIME_DIR_BASE/0" ]; then
            rc=0
            XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/0" systemctl --user restart pipewire wireplumber 2> /dev/null || rc=$?
            [ "$rc" -eq 0 ] && return 0
            return 1
        fi
        local runtime_absent=0
        path_absent "$CROS_RUNTIME_DIR_BASE/0" || runtime_absent=$?
        [ "$runtime_absent" -eq 0 ] && return 3
        return 2
    fi
    if [ ! -d "$CROS_RUNTIME_DIR_BASE/$uid" ]; then
        local runtime_absent=0
        path_absent "$CROS_RUNTIME_DIR_BASE/$uid" || runtime_absent=$?
        [ "$runtime_absent" -eq 0 ] && return 3
        return 2
    fi
    me="$(id -un 2> /dev/null || true)"
    rc=0
    if [ "$user" = "$me" ]; then
        XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" systemctl --user restart pipewire wireplumber 2> /dev/null || rc=$?
    else
        sudo -n -u "$user" env XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" systemctl --user restart pipewire wireplumber 2> /dev/null || rc=$?
    fi
    [ "$rc" -eq 0 ] && return 0
    return 1
}

wpctl_sidecar_owners() {
    # Print the distinct owners of pending wpctl default sidecars,
    # one per line, in glob order. Owner validity is the same
    # filename check restore_wpctl_default applies
    # (^[a-z_][a-z0-9_-]*$); sidecars with an invalid owner name are
    # skipped with a warning (the restore step still warns about and
    # removes them — no restart is owed for a session that cannot be
    # named). Content is deliberately not parsed: a valid-owner
    # malformed-content sidecar may cause one harmless extra restart,
    # the same trade-off as the old any-sidecar probe. stdout carries
    # ONLY the owner lines (warnings go to stderr/log), so callers
    # may capture via $( ). Collect BEFORE any restore step runs:
    # a successful restore deletes its sidecar.
    local sidecar base user seen=" "
    for sidecar in "$BACKUP_BASE_DIR"/wpctl-default-*.txt; do
        [ -e "$sidecar" ] || continue
        base="$(basename "$sidecar")"
        user="${base#wpctl-default-}"
        user="${user%.txt}"
        if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
            log_warn "Skipping PipeWire/WirePlumber restart for invalid wpctl sidecar owner '$user' ($sidecar); the sidecar restore will handle it."
            continue
        fi
        case "$seen" in
            *" $user "*) continue ;;
        esac
        seen="$seen$user "
        printf '%s\n' "$user"
    done
}

restart_pw_for_users() {
    # $* = users whose PipeWire/WirePlumber sessions to restart, in
    # order (one restart per entry; an EMPTY entry keeps the legacy
    # invoker-session form of restart_pw_for_user). Each user goes
    # through the strict restart_pw_for_user (an explicit owner is
    # restarted in THEIR session only, never the invoker's). A failed
    # attempt retains that owner's durable marker and fails uninstall;
    # a successful restart or a verified absent runtime directory clears
    # only that owner's marker. Dry-run previews one line per user.
    local user pending rc=0 failed=0 marker="$BACKUP_BASE_DIR/audio-restart-"
    for user in "$@"; do
        if [ "${DRY_RUN:-0}" = "1" ]; then
            if [ -n "$user" ]; then
                log_dryrun "Would restart PipeWire/WirePlumber for $user"
            else
                log_dryrun "Would restart PipeWire/WirePlumber for the real user session"
            fi
            continue
        fi
        pending=0
        if [ -n "$user" ] && ! path_absent "$marker$user.pending"; then
            if ! validate_restart_marker "$marker$user.pending"; then
                failed=1
                continue
            fi
            pending=1
        fi
        rc=0
        restart_pw_for_user "$user" || rc=$?
        case "$rc" in
            0)
                if [ "$pending" = 1 ]; then
                    clear_override_restart_owner "$user" || failed=1
                fi
                ;;
            3)
                log_info "No runtime session exists for $user; no PipeWire/WirePlumber restart is owed."
                if [ "$pending" = 1 ]; then
                    clear_override_restart_owner "$user" || failed=1
                fi
                ;;
            2)
                if [ "$pending" = 1 ]; then
                    log_warn "Could not resolve or safely address PipeWire/WirePlumber session for $user; the restart remains pending for retry."
                    failed=1
                else
                    log_warn "Could not resolve or safely address PipeWire/WirePlumber session for $user; continuing best-effort."
                fi
                ;;
            *)
                if [ "$pending" = 1 ]; then
                    log_warn "Could not restart PipeWire/WirePlumber for $user; the restart remains pending for retry."
                    failed=1
                elif [ -n "$user" ]; then
                    log_warn "Could not restart PipeWire/WirePlumber for $user; continuing best-effort."
                else
                    log_warn "Could not restart PipeWire/WirePlumber for the current session; the audio session may stay down until next login."
                fi
                ;;
        esac
    done
    return "$failed"
}

restart_pw_for_real_user() {
    # Restart PipeWire/WirePlumber for the real user's session via
    # restart_pw_for_users/restart_pw_for_user (the ONE helper
    # install step 4 also uses). An empty real user keeps the legacy
    # invoker-session form. Forwards restart_pw_for_users status.
    local real_user
    real_user="$(get_real_user)"
    restart_pw_for_users "$real_user"
}

# Real reads use the same privileges as the copy. A preview retries only
# permission failures with cached credentials, never an interactive prompt.
audio_read_probe() {
    if [ "${DRY_RUN:-0}" = 1 ]; then
        manifest_python "$@"
    else
        sudo python3 -c "$@"
    fi
}

alsa_baseline_type() {
    audio_read_probe "$_MANIFEST_PY_HELPERS"'
path, base, recorded = sys.argv[1:]
try:
    if recorded == "true":
        verify_backup_snapshot(base, path)
    st = os.lstat(path)
except FileNotFoundError:
    print("absent")
except PermissionError:
    sys.exit(3)
except OSError as exc:
    sys.exit(f"Cannot inspect ALSA baseline: {exc}")
else:
    print("regular" if stat.S_ISREG(st.st_mode) and st.st_size else "unsupported")
' "$1" "$BACKUP_BASE_DIR" "$2"
}

alsa_journal_source() {
    # prepare: emit a validated journal. read: return only its verified
    # source path. The persisted source is the original recorded backup,
    # which rollback copies and retains. Never read the mutable target.
    audio_read_probe "$_MANIFEST_PY_HELPERS"'
import hashlib, os, sys
from pathlib import Path

mode, base, target, live, marker, *args = sys.argv[1:]
keys = ["target", "source_kind", "was_existing", "live_capture", "backup_path", "sha256"]
try:
    if mode == "prepare":
        kind, existing, capture, backup = args
        expected = None
    else:
        path = Path(marker)
        if not stat.S_ISREG(path.lstat().st_mode):
            raise ValueError("invalid journal file")
        lines = path.read_text().splitlines()
        if len(lines) != 1 + len(keys) or lines[0] != "pending ALSA reapply v2":
            raise ValueError("unknown or incomplete journal")
        fields = [line.partition(": ") for line in lines[1:]]
        if [k for k, sep, value in fields if sep] != keys:
            raise ValueError("invalid journal fields")
        saved, kind, existing, capture, backup, expected = [f[2] for f in fields]
        if saved != target:
            raise ValueError("journal target mismatch")
    if existing not in ("true", "false", "unknown"):
        raise ValueError("invalid baseline status")
    if kind == "live" and capture == "captured":
        source = live
    elif kind == "persisted" and existing in ("true", "unknown") and capture in ("unknown", "unavailable"):
        source = backup
    elif kind == "none" and existing == "false" and capture == "unavailable" and backup == "-":
        source = ""
    else:
        raise ValueError("inconsistent ALSA source and capture status")
    digest = "-"
    if source:
        path = Path(source)
        if kind == "persisted":
            verify_backup_snapshot(base, source)
        if (not path.is_absolute() or not stat.S_ISREG(path.lstat().st_mode)
                or not path.resolve().is_relative_to(Path(base).resolve())
                or path.resolve() in (Path(target).resolve(), Path(marker).resolve())
                or (kind == "persisted" and path.resolve() == Path(live).resolve())):
            raise ValueError(f"missing or unsafe {kind} source {source}")
        with path.open("rb") as stream:
            if not os.fstat(stream.fileno()).st_size:
                raise ValueError(f"empty source {source}")
            digest = hashlib.sha256(stream.read()).hexdigest()
    if mode == "prepare":
        print("pending ALSA reapply v2")
        for key, value in zip(keys, [target, kind, existing, capture, backup, digest]):
            if value.splitlines() != [value]:
                raise ValueError("invalid journal value")
            print(f"{key}: {value}")
    elif digest != expected:
        raise ValueError(f"changed source {source}")
    else:
        print(source)
except PermissionError:
    sys.exit(3)
except (OSError, RuntimeError, ValueError) as exc:
    sys.exit(f"ALSA journal {marker}: {exc}")
' "$1" "$BACKUP_BASE_DIR" "$ASOUND_STATE" "$(alsa_live_snapshot_path)" "$(alsa_reapply_pending_path)" "${@:2}"
}

alsa_write_reapply_marker() {
    local reason="$1" marker tmp payload
    marker="$(alsa_reapply_pending_path)"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would write ALSA reapply pending marker $marker ($reason)"
        return 0
    fi
    payload="$(alsa_journal_source prepare "$2" "$3" "$4" "${5:--}")" || return 1
    backup_prepare_store || return 1
    # Publish a complete file atomically without replacing a prior
    # obligation. A crash before publication leaves the manifest intact.
    tmp="$(sudo mktemp "$marker.XXXXXX")" || return 1
    if ! printf '%s\n' "$payload" | sudo tee "$tmp" > /dev/null \
        || ! sudo chmod 0644 "$tmp" || ! sudo ln -T "$tmp" "$marker"; then
        sudo rm -f "$tmp" || true
        log_warn "Could not write ALSA reapply pending marker $marker ($reason)."
        return 1
    fi
    sudo rm -f "$tmp" || log_warn "Remove leftover temporary ALSA journal $tmp manually."
    # Publication alone does not authorize rollback. The caller reopens
    # and syncs the journal and verified source together, including retries.
    return 0
}

alsa_write_live_capture_unavailable() {
    # $1=reason — persist the live-capture-unavailable sentinel
    # (see alsa_live_capture_unavailable_path). Existence-only
    # semantics, first-write-wins, modelled on
    # alsa_write_reapply_marker. A failure blocks mixer changes.
    # Dry-run only previews (rc=0). Callers
    # additionally avoid invoking this in dry-run.
    local reason="${1:-live capture failed}" sentinel ts
    sentinel="$(alsa_live_capture_unavailable_path)"
    if [ -e "$sentinel" ] || [ -L "$sentinel" ]; then
        [ -f "$sentinel" ] && [ ! -L "$sentinel" ] || return 1
        audio_sync_snapshot "$sentinel" || return 1
        return 0
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would write live-capture-unavailable record $sentinel ($reason)"
        return 0
    fi
    ts="$(date '+%Y-%m-%d %H:%M:%S %z' 2> /dev/null || printf '%s' 'unknown-time')"
    if ! backup_prepare_store 2> /dev/null; then
        log_warn "Could not record the live-capture outcome at $sentinel ($reason); a later reinstall may recapture mutated live controls — fix backup-directory permissions."
        return 1
    fi
    local tmp
    tmp="$(sudo mktemp "$sentinel.XXXXXX")" || return 1
    if ! {
        printf '%s\n' "live ALSA capture unavailable since $ts"
        printf '%s\n' "reason: $reason"
        printf '%s\n' "fallback: persisted asound.state baseline retained for this install cycle"
    } | sudo tee "$tmp" > /dev/null 2>&1 || ! sudo chmod 0644 "$tmp" || ! sudo ln -T "$tmp" "$sentinel"; then
        sudo rm -f "$tmp" || true
        log_warn "Could not record the live-capture outcome at $sentinel ($reason); a later reinstall may recapture mutated live controls — fix backup-directory permissions."
        return 1
    fi
    sudo rm -f "$tmp" || true
    audio_sync_snapshot "$sentinel" || return 1
    return 0
}

alsa_reapply_from_file() {
    # $1=state file to reapply — `alsactl -I -f <file> restore` (-I:
    # never fall back to initializing cards when the file cannot be
    # applied; -f binds the exact file read, never a manifest-path
    # guess). On alsactl success, remove the pending marker (checked
    # rm: a stale marker just makes a later uninstall retry this same
    # idempotent restore once), then remove the live snapshot too —
    # the snapshot's lifetime is bound to this install cycle, so a
    # stale live file from a completed cycle must never be first-wins
    # kept by the next install (snapshot_alsa_live_state also
    # recapture-checks any leftover). The live snapshot is deleted
    # ONLY after the marker removal succeeds (or no marker exists):
    # if the marker rm fails, BOTH the marker and the live snapshot
    # stay, so the retry re-derives the reapply from the same live
    # source instead of falling back to the persisted file (which
    # may be absent after a was_existing=false rollback, or stale
    # vs the live tweaks the snapshot captured). On alsactl failure
    # the marker is KEPT for retry and rc=1 is returned so the
    # uninstall reports the failure honestly instead of claiming a
    # best-effort success.
    # Non-dry-run only (callers preview in dry-run).
    # The live-capture-unavailable sentinel is deleted under the
    # same marker-removal gate as the live snapshot: if the marker
    # rm fails, BOTH the live snapshot and the sentinel stay, so
    # the retry re-derives the same source decision (a persisted
    # fallback with the sentinel present must not lose the
    # sentinel while the marker survives, or a later retry could
    # prefer a bogus live snapshot). The sentinel is additionally
    # gated on the live snapshot being verified gone (! -e && ! -L
    # after its rm): a failed live rm (or a file that remains)
    # keeps the sentinel, or the next run would read the bogus
    # live snapshot as an owed orphan-live reapply.
    local state_file="$1" marker live_file sentinel_file reapply_rc=0 marker_removed=1 live_removed=1
    marker="$(alsa_reapply_pending_path)"
    live_file="$(alsa_live_snapshot_path)"
    sentinel_file="$(alsa_live_capture_unavailable_path)"
    # Recheck after rollback, immediately before invoking alsactl.
    local verified
    if ! verified="$(alsa_journal_source read)" || [ "$verified" != "$state_file" ] || [ -z "$verified" ]; then
        log_warn "ALSA source changed during rollback. Keep $marker and recover $state_file manually before retrying."
        return 1
    fi
    if sudo alsactl -I -f "$state_file" restore 2> /dev/null; then
        log_info "Reapplied ALSA mixer state from $state_file (alsactl -I -f restore)."
        if [ -e "$marker" ] || [ -L "$marker" ]; then
            if ! sudo rm -f "$marker" 2> /dev/null; then
                log_warn "ALSA state reapplied but could not remove pending-reapply marker $marker; keeping the live snapshot $live_file and the live-capture-unavailable record $sentinel_file so a later --uninstall retries the same alsactl restore from the same source — remove $marker manually."
                reapply_rc=1
                marker_removed=0
            elif { [ -e "$marker" ] || [ -L "$marker" ]; }; then
                log_warn "ALSA state reapplied but could not remove pending-reapply marker $marker (still present after the removal attempt); keeping the live snapshot $live_file and the live-capture-unavailable record $sentinel_file so a later --uninstall retries the same alsactl restore from the same source — remove $marker manually."
                reapply_rc=1
                marker_removed=0
            fi
        fi
        if [ "$marker_removed" = "1" ] && { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
            if ! sudo rm -f "$live_file" 2> /dev/null; then
                log_warn "ALSA state reapplied but could not remove live snapshot $live_file; stale live snapshot remains; next install will recapture-check it before reuse — remove $live_file manually."
                reapply_rc=1
                live_removed=0
            elif { [ -e "$live_file" ] || [ -L "$live_file" ]; }; then
                log_warn "ALSA state reapplied but could not remove live snapshot $live_file (still present after the removal attempt); stale live snapshot remains; next install will recapture-check it before reuse — remove $live_file manually."
                reapply_rc=1
                live_removed=0
            fi
        fi
        if [ "$marker_removed" = "1" ] && [ "$live_removed" = "1" ] && { [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; }; then
            if ! sudo rm -f "$sentinel_file" 2> /dev/null; then
                log_warn "ALSA state reapplied but could not remove live-capture-unavailable record $sentinel_file; it remains and will suppress live-snapshot preference until removed — remove $sentinel_file manually."
                reapply_rc=1
            fi
        elif [ "$marker_removed" = "1" ] && { [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; }; then
            log_warn "ALSA state reapplied but the live snapshot $live_file remains; keeping the live-capture-unavailable record $sentinel_file so it continues to suppress the stale live snapshot — remove $live_file and $sentinel_file manually."
        fi
        return "$reapply_rc"
    fi
    log_warn "alsactl -I -f $state_file restore failed; the ALSA reapply stays pending for retry (marker kept when present) — re-run --uninstall after resolving the failure. The restored $ASOUND_STATE file will also apply at next boot/login, but a failed restore is NOT an init fallback."
    return 1
}

# A partial rollback consumes successful records, so retain each owner
# independently until the session restart pass. mkdir is exclusive.
pending_override_owners() {
    local marker owner
    for marker in "$BACKUP_BASE_DIR"/audio-restart-*.pending; do
        [ -e "$marker" ] || [ -L "$marker" ] || continue
        owner="${marker##*/audio-restart-}"
        owner="${owner%.pending}"
        if [[ "$owner" =~ ^[a-z_][a-z0-9_-]*$ ]]; then printf '%s\n' "$owner"; fi
    done
}

validate_restart_marker() {
    local marker="$1" kind
    if ! kind="$(audio_read_probe '
import os, stat, sys
try:
    mode = os.lstat(sys.argv[1]).st_mode
except PermissionError:
    sys.exit(3)
except OSError:
    sys.exit(2)
if not stat.S_ISDIR(mode):
    print("invalid")
else:
    try:
        with os.scandir(sys.argv[1]) as entries:
            print("directory" if next(entries, None) is None else "invalid")
    except PermissionError:
        sys.exit(3)
    except OSError:
        sys.exit(2)
' "$marker")"; then
        kind=unknown
    fi
    case "$kind" in
        directory) return 0 ;;
        invalid) log_warn "Invalid restart marker $marker (it must be an empty directory). Inspect it and move it aside manually, then recreate an empty marker directory at that path before retrying --uninstall." ;;
        *) log_warn "Cannot verify restart marker $marker. Check backup directory access and retry --uninstall." ;;
    esac
    return 1
}

clear_override_restart_owner() {
    local owner="$1" marker="$BACKUP_BASE_DIR/audio-restart-$1.pending"
    [ "${DRY_RUN:-0}" != 1 ] || return 0
    [[ "$owner" =~ ^[a-z_][a-z0-9_-]*$ ]] || return 1
    validate_restart_marker "$marker" || return 1
    sudo rmdir "$marker" || {
        log_warn "Could not clear restart marker $marker for $owner. Check its permissions and contents before retrying --uninstall."
        return 1
    }
}

uninstall_audio() {
    log_section "Uninstalling Chell AVS Audio Configs"
    local rc=0 restore_rc=0 alsa_rc=0 pre_asound="absent" pre_attr="false" pre_removed="absent" pre_shared="false" removed_false_suppress=0 marker_pre=0 sentinel_pre=0 live_available=0 marker_needed=0 marker_reason="" live_file="" marker_file="" sentinel_file="" post_asound="absent" need_wp_restart=0 audio_rec_rc=0 pending_source="" alsa_live_orphan=0 alsa_uncertain=0 alsa_clear_failed=0 cleanup_marker_removed=1 cleanup_live_gone=1 tol_attr="false" tol_was="absent" tol_backup="" uncertain_warn="Cannot determine ALSA ownership for asound.state (manifest corrupt/unreadable and no attributable audio asound record, live snapshot, or recorded backup evidence); mixer untouched — repair the install manifest and re-run --uninstall." sidecar_owners="" restart_users="" real_user_for_restart="" audio_records_trigger=0
    local absent_rc=0 mixer_source_status="" preview_unknown=0
    # Sourced callers can bypass the CLI lock. Never treat an unreadable
    # directory as an empty set of restart markers and saved policies.
    if { [ ! -r "$BACKUP_BASE_DIR" ] || [ ! -x "$BACKUP_BASE_DIR" ]; } && ! path_absent "$BACKUP_BASE_DIR"; then
        log_warn "Cannot enumerate recovery markers at $BACKUP_BASE_DIR. Check read and search access before retrying --uninstall."
        [ "${DRY_RUN:-0}" = 1 ] && return 0
        return 1
    fi
    manifest_path_absent || absent_rc=$?
    if [ "$absent_rc" -eq 2 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_warn "Unreadable install manifest at $MANIFEST_FILE; dry-run preview only, a real uninstall would abort."
        else
            log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); refusing to uninstall."
            return 1
        fi
    fi
    live_file="$(alsa_live_snapshot_path)"
    marker_file="$(alsa_reapply_pending_path)"
    sentinel_file="$(alsa_live_capture_unavailable_path)"
    if [ -e "$marker_file" ] || [ -L "$marker_file" ]; then
        marker_pre=1
    fi
    # Live-capture-unavailable sentinel: this cycle's original live
    # capture failed, so the persisted fallback is the decision even
    # if a bogus/promoted live file happens to be present. A sentinel
    # therefore suppresses live preference (and the orphan-live
    # reading below) for this run.
    if [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; then
        sentinel_pre=1
    fi
    if [ -s "$live_file" ] && [ "$sentinel_pre" != "1" ]; then
        live_available=1
    fi
    # Pre-read (before rollback) the asound.state record state AND
    # its audio attribution — the ALSA reapply below must run only
    # for an audio-attributable record this run (or a pending marker
    # from an earlier attempt) actually restored: was_existing=false
    # means rollback removes the file alsactl created (only a live
    # snapshot can still be reapplied then), no record means a bare
    # re-run/legacy manifest must not clobber live mixer tweaks with
    # an unconditional alsactl restore (A11), and a record owned only
    # by another component must not trigger audio's reapply at all.
    # Tokens are carried in $pre_asound/$pre_attr/$pre_removed/
    # $pre_shared: "corrupt"/"unknown" (fail-closed on an
    # unparsable/malformed manifest) is worded as unreadable below,
    # distinct from "absent".
    if [ "$absent_rc" != 0 ]; then
        read -r pre_asound pre_attr pre_removed pre_shared <<< "$(manifest_asound_pre_read "$ASOUND_STATE")"
    fi
    [ -n "$pre_asound" ] || pre_asound="absent"
    [ -n "$pre_attr" ] || pre_attr="false"
    [ -n "$pre_removed" ] || pre_removed="absent"
    [ -n "$pre_shared" ] || pre_shared="false"
    # Tolerant evidence scan (read-only): ignores sibling
    # user/components malformation and was_existing typing, so a
    # corrupt strict pre-read caused by an UNRELATED malformed
    # record does not erase an attributable audio asound record
    # (used for the corrupt marker decision below and for the
    # marker's attributable content fields). Skipped with no
    # manifest file (defaults already read as no evidence).
    if [ "$absent_rc" != 0 ]; then
        {
            IFS= read -r tol_attr || true
            IFS= read -r tol_was || true
            IFS= read -r tol_backup || true
            IFS= read -r mixer_source_status || true
        } <<< "$(manifest_asound_tolerant_evidence "$ASOUND_STATE")"
        [ -n "$tol_attr" ] || tol_attr="false"
        [ -n "$tol_was" ] || tol_was="absent"
    fi
    # removed=false suppression: an attributable record install never
    # removed (explicit removed=false, or a non-bool removed readable
    # only as the conservative "false" token) means rollback preserves
    # the current file untouched — there is nothing install took away
    # to reapply, so neither a new marker nor any alsactl restore (live
    # or persisted) may run for this record. A stale pre-existing
    # marker, the live snapshot AND the live-capture-unavailable
    # sentinel are cleared BEFORE rollback (checked rm; failure
    # sets alsa_rc=1 and trips the fail-closed gate below) so
    # neither can owe a
    # reapply on the next run when this run's rollback drops the
    # record but then fails on a sibling: if the clear waited for the
    # post-rollback suppress branch, a sibling failure would return
    # before it and the retry (record already gone) would apply the
    # preserved state from the stale marker, or — with only the
    # marker cleared — auto-apply the stale live snapshot via the
    # orphan-live reading below, clobbering user tweaks since
    # install. Deleting the live snapshot here too makes the
    # orphan-live reading unambiguous: only legacy
    # marker-write-failure cycles (which never reached a suppressed
    # clear) leave a live snapshot behind as an owed reapply. The
    # post-rollback suppress branch below keeps its clearing as an
    # idempotent backstop. The sentinel is cleared LAST, only once
    # the marker and the live snapshot are verified gone (! -e &&
    # ! -L after their rms): deleting it while a bogus live file
    # remains would let a later run read that file as an owed
    # orphan-live reapply (the fail-closed gate below also keeps
    # the record intact, so the retry re-enters this suppression).
    # Dry-run previews only (the post-rollback dry branch announces
    # the removals; nothing is deleted here).
    if [ "$pre_attr" = "true" ] && [ "$pre_removed" = "false" ]; then
        removed_false_suppress=1
        cleanup_marker_removed=1
        cleanup_live_gone=1
        if [ "${DRY_RUN:-0}" != "1" ] && { [ -e "$marker_file" ] || [ -L "$marker_file" ]; }; then
            if ! sudo rm -f "$marker_file" 2> /dev/null; then
                log_warn "Could not remove stale alsactl reapply marker $marker_file before rollback (record was never removed by install); remove it manually."
                alsa_rc=1
                alsa_clear_failed=1
                cleanup_marker_removed=0
            elif { [ -e "$marker_file" ] || [ -L "$marker_file" ]; }; then
                log_warn "Could not remove stale alsactl reapply marker $marker_file before rollback (record was never removed by install; still present after the removal attempt); remove it manually."
                alsa_rc=1
                alsa_clear_failed=1
                cleanup_marker_removed=0
            else
                log_info "Removed stale alsactl reapply marker $marker_file (record was never removed by install)."
            fi
        fi
        if [ "${DRY_RUN:-0}" != "1" ] && { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
            if ! sudo rm -f "$live_file" 2> /dev/null; then
                log_warn "Could not remove stale live ALSA snapshot $live_file before rollback (record was never removed by install); remove it manually."
                alsa_rc=1
                alsa_clear_failed=1
                cleanup_live_gone=0
            elif { [ -e "$live_file" ] || [ -L "$live_file" ]; }; then
                log_warn "Could not remove stale live ALSA snapshot $live_file before rollback (record was never removed by install; still present after the removal attempt); remove it manually."
                alsa_rc=1
                alsa_clear_failed=1
                cleanup_live_gone=0
            else
                log_info "Removed stale live ALSA snapshot $live_file (record was never removed by install)."
                live_available=0
            fi
        fi
        if [ "${DRY_RUN:-0}" != "1" ] && { [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; }; then
            if [ "$cleanup_marker_removed" != "1" ] || [ "$cleanup_live_gone" != "1" ]; then
                log_warn "Keeping live-capture-unavailable record $sentinel_file before rollback until the stale marker and live snapshot are removed (record was never removed by install); remove it manually once they are gone."
                alsa_rc=1
                alsa_clear_failed=1
            elif ! sudo rm -f "$sentinel_file" 2> /dev/null; then
                log_warn "Could not remove live-capture-unavailable record $sentinel_file before rollback (record was never removed by install); remove it manually."
                alsa_rc=1
                alsa_clear_failed=1
            else
                log_info "Removed live-capture-unavailable record $sentinel_file (record was never removed by install)."
                sentinel_pre=0
            fi
        fi
    fi
    # Fail-closed suppression gate: a failed pre-clear above must
    # not let rollback drop the record while the failed-to-clear
    # marker/live/sentinel survives to owe a bogus reapply on the
    # retry. Abort before rollback with the record intact; the
    # retry re-enters suppression and re-clears. Dry-run previews
    # only (nothing is cleared there).
    if [ "$removed_false_suppress" = "1" ] && [ "$alsa_clear_failed" = "1" ] && [ "${DRY_RUN:-0}" != "1" ]; then
        log_warn "Could not clear stale ALSA reapply artifacts before rollback; aborting before rollback so the asound record stays intact — fix backup-directory permissions (or remove $marker_file, $live_file and $sentinel_file manually) and re-run --uninstall."
        return 1
    fi
    # Orphan live snapshot (retry honesty when a previous run could
    # not persist its marker): a non-empty live snapshot with NO
    # asound record (pre-read absent) and NO pending marker at
    # uninstall start is treated as a pending reapply owed from a
    # previous attempt — the marker is (re)written below and the
    # live snapshot is reapplied after a successful rollback. The
    # ambiguity is inherent: a leftover live snapshot normally only
    # remains when a cycle did not complete cleanly (successful
    # reapplies delete it, and a suppressed removed=false cycle
    # deletes it above too, so it cannot masquerade as an owed
    # reapply on the next run — only legacy marker-write-failure
    # cycles leave one behind here). A sentinel present at start
    # voids the orphan reading too: that live file is a stale or
    # bogus leftover of a cycle whose original capture was
    # unavailable, never an owed reapply. Treating it as owed risks one
    # idempotent reapply if it is somehow stale; treating it as
    # stale would silently drop a genuinely owed reapply when the
    # previous run's marker write failed. Uninstall-first therefore
    # prefers the owed reading; install-first still discards it via
    # the stale guard in snapshot_alsa_live_state. Suppression above
    # voids the orphan reading for this run (a removed=false record
    # is present, so pre_asound is not absent anyway).
    if [ "$removed_false_suppress" != "1" ] && [ "$pre_asound" = "absent" ] && [ "$marker_pre" != "1" ] && [ "$sentinel_pre" != "1" ] && [ -s "$live_file" ]; then
        alsa_live_orphan=1
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Would treat leftover live ALSA snapshot $live_file as a pending reapply (no asound record and no pending-reapply marker) and run alsactl -I -f $live_file restore after rollback"
        else
            log_info "Treating leftover live ALSA snapshot $live_file as a pending reapply (no asound record and no pending-reapply marker at uninstall start); it will be reapplied after rollback."
        fi
    fi
    # Pending-reapply marker: persist BEFORE rollback when this run
    # may restore an attributable asound record — was_existing=true
    # (persisted file is the reapply source) OR was_existing=false
    # with a non-empty live snapshot (rollback removes the persisted
    # file alsactl created, so the live snapshot is the ONLY reapply
    # source; without the marker a sibling failure or a failed
    # restore would lose the owed reapply) — or a marker already
    # exists from a previous attempt. Rollback may restore
    # asound.state yet still fail on a sibling record, and the
    # retry's pre-read (record already gone) must still know the
    # alsactl reapply is owed. A corrupt pre-read writes the marker
    # only with attributable evidence (the tolerant scan finds an
    # audio asound record, or a usable live snapshot is present);
    # corrupt WITHOUT evidence writes no marker — ALSA ownership
    # cannot be proven, so the mixer is left untouched, the run
    # fails honestly, and repairing the manifest + retrying is the
    # recovery (a bogus conservative marker would later reload the
    # CURRENT asound.state and clobber unsaved tweaks). A
    # removed=false attributable record never writes a marker
    # (suppression above). The sentinel suppresses the live source
    # everywhere below: was_existing=false with the sentinel owes
    # nothing (no persisted baseline, live unavailable), while
    # was_existing=true owes the persisted source.
    if [ "$removed_false_suppress" = "1" ]; then
        marker_needed=0
    elif [ "$marker_pre" = "1" ]; then
        marker_needed=1
        marker_reason="pending ALSA reapply from a previous uninstall attempt"
    elif [ "$pre_asound" = "true" ] && [ "$pre_attr" = "true" ]; then
        marker_needed=1
        marker_reason="attributable was_existing=true asound record present before rollback"
    elif [ "$pre_asound" = "false" ] && [ "$pre_attr" = "true" ] && [ "$live_available" = "1" ]; then
        marker_needed=1
        marker_reason="attributable was_existing=false asound record with a live snapshot present before rollback"
    elif [ "$pre_asound" = "corrupt" ] && [ "$tol_attr" = "true" ] && [ "$tol_was" != "false" ]; then
        marker_needed=1
        marker_reason="corrupt pre-read but attributable audio asound record present"
    elif [ "$pre_asound" = "corrupt" ] && [ "$live_available" = "1" ]; then
        marker_needed=1
        marker_reason="corrupt pre-read but live ALSA snapshot present"
    elif [ "$alsa_live_orphan" = "1" ]; then
        marker_needed=1
        marker_reason="leftover live ALSA snapshot with no asound record or pending marker (orphan live snapshot)"
    fi
    # Corrupt without attributable evidence: no marker, no alsactl
    # reapply may run, and the run fails honestly (non-dry).
    # Rollback still proceeds on its own terms — structural
    # corruption makes it fail before modifying anything, a
    # malformed sibling keeps its record while any real audio
    # records (none attributable here) would roll back normally.
    # After repair + retry the pre-read is clean, no marker/live
    # evidence exists, and nothing is reloaded: zero alsactl.
    # Dry-run only previews (rc stays 0).
    if [ "$pre_asound" = "corrupt" ] && [ "$marker_needed" != "1" ] && [ "$removed_false_suppress" != "1" ]; then
        alsa_uncertain=1
        log_warn "$uncertain_warn"
        if [ "${DRY_RUN:-0}" != "1" ]; then
            alsa_rc=1
        fi
    fi
    if [ "$marker_needed" = 1 ] && [ "$marker_pre" = 0 ] && [ "$live_available" = 0 ] && [ "$mixer_source_status" = file-only ]; then
        log_warn "ALSA backup supports file rollback only. Cannot reapply mixer state from an empty or non-regular file."
        marker_needed=0
        if [ "${DRY_RUN:-0}" != 1 ]; then alsa_rc=1; fi
    fi
    if [ "$marker_needed" = "1" ] && [ "$marker_pre" != "1" ]; then
        local marker_source_kind marker_was_content marker_live_capture_content marker_backup_arg
        if [ "$live_available" = "1" ]; then
            marker_source_kind="live"
            pending_source="$live_file"
        else
            marker_source_kind="persisted"
            pending_source="$tol_backup"
        fi
        if [ "$pre_asound" = "true" ] || [ "$pre_asound" = "false" ]; then
            marker_was_content="$pre_asound"
        elif [ "$tol_was" = "true" ] || [ "$tol_was" = "false" ]; then
            marker_was_content="$tol_was"
        else
            marker_was_content="unknown"
        fi
        if [ "$sentinel_pre" = "1" ]; then
            marker_live_capture_content="unavailable"
        elif [ -s "$live_file" ]; then
            marker_live_capture_content="captured"
        else
            marker_live_capture_content="unknown"
        fi
        marker_backup_arg="$tol_backup"
        if ! alsa_write_reapply_marker "$marker_reason" "$marker_source_kind" "$marker_was_content" "$marker_live_capture_content" "$marker_backup_arg"; then
            # Fail-closed gate: the marker could not be persisted,
            # so abort BEFORE rollback_component (and before the
            # no-manifest completion below). Rollback persists its
            # successes incrementally with no transaction — a
            # sibling failure would consume the asound record and
            # the persisted-only obligation would be unrecoverable
            # (no live orphan could re-derive it). Record intact,
            # live/sentinel retained; fixing the backup dir and
            # re-running --uninstall completes the cycle.
            if [ "${DRY_RUN:-0}" != "1" ]; then
                log_warn "pending reapply could not be persisted (marker $marker_file); aborting before rollback so the asound record stays intact — verify the original snapshot is a nonempty regular file inside the backup directory and check backup-dir permissions before retrying."
                return 1
            fi
        fi
    fi
    if [ "$marker_needed" = "1" ] && { [ "$marker_pre" = "1" ] || [ "${DRY_RUN:-0}" != "1" ]; }; then
        local journal_rc=0
        pending_source="$(alsa_journal_source read)" || journal_rc=$?
        if [ "$journal_rc" = 3 ] && [ "${DRY_RUN:-0}" = 1 ]; then
            preview_unknown=1
        elif [ "$journal_rc" != 0 ]; then
            log_warn "Cannot verify pending ALSA source. Keep $marker_file and restore the original snapshot manually before retrying --uninstall. The published journal has not passed its sync check."
            return 1
        else
            audio_sync_snapshot "$marker_file" ${pending_source:+"$pending_source"} || return 1
        fi
    fi
    if [ "$absent_rc" -eq 0 ]; then
        # The wpctl sidecar can outlive a manually deleted manifest, so
        # still attempt its restore before the no-op return — restarting
        # the session first (best effort) so wpctl can reach it, same
        # order as the manifest path. With no sidecar there is nothing
        # to do at all (and no restart): a clean system is an
        # idempotent no-op and `setup.sh --uninstall --dry-run` passes.
        local sidecar found_sidecar=0 sidecar_owners=""
        for sidecar in "$BACKUP_BASE_DIR"/wpctl-default-*.txt; do
            if [ -e "$sidecar" ] || [ -L "$sidecar" ]; then
                found_sidecar=1
                break
            fi
        done
        if [ "$found_sidecar" = "1" ] || [ -n "$(pending_override_owners)" ]; then
            # Collect owners BEFORE the restore deletes sidecars and
            # restart EACH owner's own session (never the invoker's
            # on an explicit owner's behalf); invalid owners are
            # skipped+warned by the collector. A sidecar-only run
            # with no valid owner restarts nobody — the restore
            # below reports malformed sidecars. The restart
            # precedes the restore so wpctl can reach each session;
            # the restore additionally polls per owner for readiness.
            sidecar_owners="$({
                wpctl_sidecar_owners
                pending_override_owners
            } | awk 'NF && !seen[$0]++')"
            if [ -n "$sidecar_owners" ]; then
                # Validated usernames contain no spaces or glob
                # characters, so word-splitting is the intended
                # one-owner-per-argument expansion.
                # shellcheck disable=SC2086
                restart_pw_for_users $sidecar_owners || restore_rc=1
            fi
            restore_wpctl_default || restore_rc=1
        fi
        # A journal outlives the manifest. Only an explicit no-baseline
        # outcome may enter stale cleanup without applying a snapshot.
        if [ "$marker_needed" = "1" ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                if [ "$preview_unknown" = 1 ]; then
                    log_dryrun "Pending ALSA recovery is indeterminate without read access to the snapshot."
                elif [ -n "$pending_source" ]; then
                    log_dryrun "Would run alsactl -I -f $pending_source restore to reapply the pending ALSA state and remove marker $marker_file"
                else
                    local stale_suffix=""
                    if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                        stale_suffix="; would remove live ALSA snapshot $live_file"
                    fi
                    if [ "$sentinel_pre" = "1" ]; then
                        stale_suffix="$stale_suffix; would remove live-capture-unavailable record $sentinel_file"
                    fi
                    log_dryrun "Would remove stale ALSA reapply marker $marker_file (no ALSA state left to reapply)$stale_suffix"
                fi
            elif [ -n "$pending_source" ]; then
                alsa_reapply_from_file "$pending_source" || restore_rc=1
            else
                # Removal order: stale marker first (checked rm),
                # then any bogus live snapshot (checked rm,
                # verified gone), and the sentinel LAST, only
                # once both are gone. If the marker rm fails the
                # sentinel is retained even though the live file
                # is gone (the retry's stale-marker branch cleans
                # up); if the live file remains, retaining the
                # sentinel stops the next run reading it as an
                # owed orphan-live reapply.
                log_info "No live ALSA snapshot and no $ASOUND_STATE to reapply; removing stale pending-reapply marker $marker_file."
                cleanup_marker_removed=1
                cleanup_live_gone=1
                if [ -e "$marker_file" ] || [ -L "$marker_file" ]; then
                    if ! sudo rm -f "$marker_file" 2> /dev/null; then
                        log_warn "Could not remove stale ALSA reapply marker $marker_file; remove it manually."
                        restore_rc=1
                        cleanup_marker_removed=0
                    elif { [ -e "$marker_file" ] || [ -L "$marker_file" ]; }; then
                        log_warn "Could not remove stale ALSA reapply marker $marker_file (still present after the removal attempt); remove it manually."
                        restore_rc=1
                        cleanup_marker_removed=0
                    fi
                fi
                if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                    if ! sudo rm -f "$live_file" 2> /dev/null; then
                        log_warn "Could not remove stale live ALSA snapshot $live_file; remove it manually."
                        restore_rc=1
                        cleanup_live_gone=0
                    elif { [ -e "$live_file" ] || [ -L "$live_file" ]; }; then
                        log_warn "Could not remove stale live ALSA snapshot $live_file (still present after the removal attempt); remove it manually."
                        restore_rc=1
                        cleanup_live_gone=0
                    fi
                fi
                if [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; then
                    if [ "$cleanup_marker_removed" != "1" ] || [ "$cleanup_live_gone" != "1" ]; then
                        log_warn "Keeping live-capture-unavailable record $sentinel_file until the stale marker and live snapshot are gone; a later --uninstall will remove it then — remove $sentinel_file manually only once $marker_file and $live_file are gone."
                    elif ! sudo rm -f "$sentinel_file" 2> /dev/null; then
                        log_warn "Could not remove live-capture-unavailable record $sentinel_file; remove it manually."
                        restore_rc=1
                    fi
                fi
            fi
        elif [ "$sentinel_pre" = "1" ]; then
            # Sentinel-only stale leftover (no record, no marker):
            # a completed cycle whose sentinel cleanup failed.
            # No alsactl — applying the CURRENT asound.state on
            # the sentinel alone would clobber unsaved tweaks.
            # Checked-remove a bogus live snapshot FIRST
            # (verified gone) and the sentinel only afterwards:
            # deleting the sentinel while the live file remains
            # would let the next run apply it as orphan-live.
            if [ "${DRY_RUN:-0}" = "1" ]; then
                local stale_suffix=""
                if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                    stale_suffix="; would remove live ALSA snapshot $live_file"
                fi
                log_dryrun "Would remove stale live-capture-unavailable record $sentinel_file (no asound record, no pending-reapply marker, and no ALSA reapply owed)$stale_suffix"
            else
                log_warn "A live-capture-unavailable record $sentinel_file remains with no asound record or pending-reapply marker; removing it without applying any ALSA state."
                cleanup_live_gone=1
                if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                    if ! sudo rm -f "$live_file" 2> /dev/null; then
                        log_warn "Could not remove stale live ALSA snapshot $live_file; remove it manually."
                        restore_rc=1
                        cleanup_live_gone=0
                    elif { [ -e "$live_file" ] || [ -L "$live_file" ]; }; then
                        log_warn "Could not remove stale live ALSA snapshot $live_file (still present after the removal attempt); remove it manually."
                        restore_rc=1
                        cleanup_live_gone=0
                    fi
                fi
                if [ "$cleanup_live_gone" = "1" ]; then
                    if ! sudo rm -f "$sentinel_file" 2> /dev/null; then
                        log_warn "Could not remove live-capture-unavailable record $sentinel_file; remove it manually."
                        restore_rc=1
                    fi
                else
                    log_warn "Keeping live-capture-unavailable record $sentinel_file until the stale live snapshot $live_file is removed; a later --uninstall will remove it then — remove $sentinel_file manually only once $live_file is gone."
                fi
            fi
        fi
        log_warn "No install manifest found at $MANIFEST_FILE; nothing to roll back."
        return "$restore_rc"
    fi
    # Restart only affected sessions, each in its owner's own
    # session: collect the distinct VALID sidecar owners BEFORE
    # rollback (the wpctl restore later deletes the sidecars) and
    # restart each of them via the strict per-user helper — an
    # explicit owner's session is never replaced by the invoker's.
    # The invoking (real) user's session joins that set ONLY when
    # the audio-records trigger fires (rc 0 = audio records present,
    # checked BEFORE rollback drops them; rc 2 = corrupt-ish
    # manifest, e.g. a malformed record of another component: the
    # per-record rollback may still succeed, a restart is
    # best-effort/harmless, and skipping it would lose the
    # WirePlumber reload for audio configs that do roll back — so
    # rc 2 also counts as "audio-triggered"), and only once when
    # the real user already owns a sidecar. An
    # unrelated-component-only manifest with no valid sidecar owner
    # must not bounce any session. Sidecars with an invalid owner
    # name are skipped+warned by the collector (the restore step
    # retains them); their content is not parsed here — at worst
    # one unnecessary (harmless, best-effort) restart for a
    # valid-owner malformed sidecar.
    sidecar_owners="$(wpctl_sidecar_owners)"
    audio_rec_rc=0
    manifest_has_audio_records || audio_rec_rc=$?
    if [ "$audio_rec_rc" -ne 1 ]; then
        audio_records_trigger=1
    fi
    # Include potential restore owners even if a target still exists.
    # Shared releases defer the reload to the final owner.
    local override_owners
    if ! override_owners="$(manifest_audio_override_owners)"; then
        if [ "${DRY_RUN:-0}" != "1" ]; then
            log_error "Cannot determine WirePlumber override owners from $MANIFEST_FILE. Check manifest and home directory access before retrying --uninstall."
            return 1
        fi
        log_warn "Cannot determine WirePlumber override owners. A real uninstall would abort before rollback."
        override_owners=""
    fi
    local owner
    if [ "${DRY_RUN:-0}" != 1 ]; then
        while read -r owner; do
            [ -n "$owner" ] || continue
            backup_prepare_store || return 1
            local restart_dir="$BACKUP_BASE_DIR/audio-restart-$owner.pending"
            if path_absent "$restart_dir"; then
                sudo mkdir "$restart_dir" || return 1
            else
                validate_restart_marker "$restart_dir" || return 1
            fi
            audio_sync_snapshot "$restart_dir" || return 1
        done <<< "$override_owners"
    fi
    override_owners="$(
        printf '%s\n' "$override_owners"
        pending_override_owners
    )"
    restart_users="$(printf '%s\n' "$sidecar_owners" "$override_owners" | awk 'NF && !seen[$0]++')"
    real_user_for_restart=""
    if [ "$audio_records_trigger" = "1" ]; then
        real_user_for_restart="$(get_real_user)"
        if [ -n "$real_user_for_restart" ] && ! [[ "$real_user_for_restart" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
            log_warn "Skipping PipeWire/WirePlumber restart for invalid real user name '$real_user_for_restart' (from get_real_user); the restart is best-effort, so other affected sessions are unaffected."
        elif [ -n "$real_user_for_restart" ] && ! printf '%s\n' "$restart_users" | grep -qxF -- "$real_user_for_restart"; then
            restart_users="${restart_users:+$restart_users
}$real_user_for_restart"
        fi
    fi
    need_wp_restart=0
    if [ -n "$restart_users" ] || [ "$audio_records_trigger" = "1" ]; then
        need_wp_restart=1
    fi
    rollback_component "audio" || rc=1
    if [ "$rc" -ne 0 ]; then
        log_error "Audio rollback failed; ALSA/WirePlumber restore deferred until rollback succeeds; re-run --uninstall."
        return "$rc"
    fi
    # Generic rollback may leave out-of-scope records while returning zero.
    # Keep the sidecars until every audio-owned record has been released.
    if [ "${DRY_RUN:-0}" != "1" ] && ! manifest_verify_component_released audio; then
        log_error "Audio rollback incomplete; audio records remain or the manifest cannot be verified. ALSA/WirePlumber restore deferred; repair the manifest or scope and rerun --uninstall."
        return 1
    fi
    # Restart PipeWire/WirePlumber FIRST (A5), but only the affected
    # sessions (need_wp_restart above): a restart after the
    # alsactl/wpctl restores below would renumber nodes and could
    # reapply WirePlumber's own default over the restored one;
    # restarting first also brings a down session up so the wpctl
    # restore can reach it (instead of destroying its sidecar). The
    # wpctl restore itself additionally polls per owner for session
    # readiness before resolving (wpctl_wait_ready_for_user in
    # restore_wpctl_default). Each sidecar owner is restarted in
    # their own session via the strict helper; the invoking real
    # user is in the set only when audio records triggered it
    # (union built above, deduped). An empty real user (audio
    # trigger with no detected real user) keeps the legacy
    # invoker-session restart via restart_pw_for_real_user.
    if [ "$need_wp_restart" = "1" ]; then
        if [ -n "$restart_users" ]; then
            # Sidecar owners are regex-validated by
            # wpctl_sidecar_owners and the real user is gated by
            # the same username regex above before joining the
            # union, so every token here contains no spaces or
            # glob characters and word-splitting is the intended
            # expansion; downstream strict gates in
            # restart_pw_for_user contain any bogus token that
            # somehow reaches them.
            # shellcheck disable=SC2086
            restart_pw_for_users $restart_users || restore_rc=1
        fi
        if [ "$audio_records_trigger" = "1" ] && [ -z "$real_user_for_restart" ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would restart PipeWire/WirePlumber for the real user session"
            else
                restart_pw_for_real_user || restore_rc=1
            fi
        fi
    elif [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would skip PipeWire/WirePlumber restart (no wpctl sidecar and no audio manifest records)"
    fi
    # Reapply the journal's verified source with alsactl -I -f.
    # Prefer the live snapshot to preserve unsaved controls. When
    # capture failed, use the recorded backup, since the active state
    # file can change between attempts. -I prevents fallback to init.
    # Defer while another owner still holds the record and retain
    # the journal until reapply succeeds.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        # Dry-run rollback does not drop records, so preview from
        # the pre-read + marker + live snapshot instead of a
        # post-rollback read.
        if [ "$removed_false_suppress" = "1" ]; then
            local dry_sentinel_suffix=""
            if [ "$sentinel_pre" = "1" ]; then
                dry_sentinel_suffix="; would remove live-capture-unavailable record $sentinel_file"
            fi
            if [ "$marker_pre" = "1" ]; then
                if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                    log_dryrun "Would remove stale alsactl reapply marker $marker_file (record was never removed by install); would remove live ALSA snapshot $live_file; would not run alsactl restore$dry_sentinel_suffix"
                else
                    log_dryrun "Would remove stale alsactl reapply marker $marker_file (record was never removed by install); would not run alsactl restore$dry_sentinel_suffix"
                fi
            elif { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                log_dryrun "Would preserve current ALSA state (asound record was never removed by install; preserving current state); would remove live ALSA snapshot $live_file; would not run alsactl restore$dry_sentinel_suffix"
            else
                log_dryrun "Would preserve current ALSA state (asound record was never removed by install; preserving current state); would not run alsactl restore$dry_sentinel_suffix"
            fi
        elif [ "$pre_shared" = "true" ] && [ "$pre_attr" = "true" ] && { [ "$pre_asound" = "true" ] || [ "$pre_asound" = "false" ]; }; then
            log_dryrun "Would defer alsactl restore (shared record; last owner restores)"
        elif [ "$preview_unknown" = 1 ]; then
            log_dryrun "Pending ALSA recovery is indeterminate without read access to the snapshot."
        elif [ "$mixer_source_status" = file-only ] && [ "$marker_needed" = 0 ]; then
            log_dryrun "Would restore the ALSA file without a mixer replay."
        elif [ -n "$pending_source" ]; then
            log_dryrun "Would run alsactl -I -f $pending_source restore to reapply the pre-install ALSA mixer state"
        elif [ "$sentinel_pre" = "1" ]; then
            local dry_live_suffix=""
            if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                dry_live_suffix="; would remove live ALSA snapshot $live_file"
            fi
            log_dryrun "Would skip alsactl restore (original live ALSA capture was unavailable for this install cycle and no persisted asound.state baseline exists to reapply)$dry_live_suffix; would remove live-capture-unavailable record $sentinel_file"
        elif [ "$marker_pre" = "1" ] || [ "$marker_needed" = "1" ]; then
            log_dryrun "Would remove stale ALSA reapply marker $marker_file (no live snapshot and no $ASOUND_STATE to reapply)"
        elif [ "$pre_asound" = "false" ]; then
            log_dryrun "Would skip alsactl restore ($ASOUND_STATE did not exist before install and was removed by rollback)"
        elif [ "$pre_asound" = "corrupt" ]; then
            log_dryrun "Would skip alsactl restore (asound.state record status unreadable (corrupt manifest?))"
        elif [ "$pre_asound" = "true" ]; then
            log_dryrun "Would skip alsactl restore (asound.state record is not owned by audio)"
        else
            log_dryrun "Would skip alsactl restore (no asound.state record rolled back)"
        fi
    else
        post_asound="$(manifest_asound_pre_read "$ASOUND_STATE")"
        post_asound="${post_asound%% *}"
        [ -n "$post_asound" ] || post_asound="absent"
        if [ "$removed_false_suppress" = "1" ]; then
            log_info "asound record was never removed by install; preserving current state (no alsactl restore)."
            # Backstop for the pre-rollback clear (above): only a
            # marker (live snapshot or sentinel) that still exists
            # now (the pre-clear failed, or one appeared since) is
            # retried here; one the pre-clear already removed skips
            # this branch entirely.
            cleanup_marker_removed=1
            cleanup_live_gone=1
            if [ -e "$marker_file" ] || [ -L "$marker_file" ]; then
                if ! sudo rm -f "$marker_file" 2> /dev/null; then
                    log_warn "could not remove stale reapply marker $marker_file (record was never removed by install); remove it manually."
                    alsa_rc=1
                    cleanup_marker_removed=0
                elif { [ -e "$marker_file" ] || [ -L "$marker_file" ]; }; then
                    log_warn "could not remove stale reapply marker $marker_file (record was never removed by install; still present after the removal attempt); remove it manually."
                    alsa_rc=1
                    cleanup_marker_removed=0
                else
                    log_info "Removed stale alsactl reapply marker $marker_file (record was never removed by install)."
                fi
            fi
            if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                if ! sudo rm -f "$live_file" 2> /dev/null; then
                    log_warn "could not remove stale live ALSA snapshot $live_file (record was never removed by install); remove it manually."
                    alsa_rc=1
                    cleanup_live_gone=0
                elif { [ -e "$live_file" ] || [ -L "$live_file" ]; }; then
                    log_warn "could not remove stale live ALSA snapshot $live_file (record was never removed by install; still present after the removal attempt); remove it manually."
                    alsa_rc=1
                    cleanup_live_gone=0
                else
                    log_info "Removed stale live ALSA snapshot $live_file (record was never removed by install)."
                fi
            fi
            if [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; then
                if [ "$cleanup_marker_removed" != "1" ] || [ "$cleanup_live_gone" != "1" ]; then
                    log_warn "Keeping live-capture-unavailable record $sentinel_file until the stale marker and live snapshot are removed (record was never removed by install); remove it manually once they are gone."
                    alsa_rc=1
                elif ! sudo rm -f "$sentinel_file" 2> /dev/null; then
                    log_warn "could not remove live-capture-unavailable record $sentinel_file (record was never removed by install); remove it manually."
                    alsa_rc=1
                else
                    log_info "Removed live-capture-unavailable record $sentinel_file (record was never removed by install)."
                fi
            fi
        elif [ "$post_asound" = "true" ] || [ "$post_asound" = "false" ] || [ "$post_asound" = "corrupt" ]; then
            # Record still present (or status still unreadable): not
            # restored by this run.
            if [ "$pre_asound" = "corrupt" ] && { [ "$marker_needed" = "1" ] || [ "$marker_pre" = "1" ]; }; then
                # Corrupt pre-read owed a reapply (marker written
                # this run or pre-existing) but the post-rollback
                # state still cannot prove the record was restored:
                # defer honestly as a failure, marker kept.
                log_warn "asound.state record status was unreadable before rollback and is still present/unreadable after it; deferring alsactl reapply and keeping the pending-reapply marker $marker_file; fix the manifest/record, then re-run --uninstall."
                alsa_rc=1
            elif [ "$alsa_uncertain" = "1" ]; then
                # Corrupt without attributable evidence: ownership
                # still cannot be proven after rollback; reuse the
                # uncertain warning (not an info-skip) and fail.
                log_warn "$uncertain_warn"
                alsa_rc=1
            elif [ "$marker_pre" = "1" ] || [ "$marker_needed" = "1" ] || { [ "$pre_attr" = "true" ] && { [ "$pre_asound" = "true" ] || [ "$pre_asound" = "false" ]; }; }; then
                # Shared-deferral wording applies for an attributable
                # record still present regardless of was_existing
                # true/false: the file was NOT removed/restored yet.
                if [ "$marker_pre" = "1" ] || [ "$marker_needed" = "1" ]; then
                    log_warn "asound.state record was not restored by this uninstall (still present in the manifest — audio released its share or the record was retained); skipping alsactl reapply for now and keeping the pending-reapply marker $marker_file until the last owning component rolls back; re-run --uninstall after that."
                else
                    log_warn "asound.state record was not restored by this uninstall (still present in the manifest — audio released its share or the record was retained); skipping alsactl reapply for now until the last owning component rolls back; re-run --uninstall after that."
                fi
            elif [ "$pre_asound" = "true" ]; then
                log_info "asound.state record is not owned by audio (or was not rolled back by this run); skipping alsactl restore."
            elif [ "$pre_asound" = "false" ]; then
                log_info "asound.state record was not rolled back by this run; skipping alsactl restore."
            else
                log_info "asound.state record status unreadable (corrupt manifest?); skipping alsactl restore."
            fi
        elif [ -n "$pending_source" ]; then
            alsa_reapply_from_file "$pending_source" || alsa_rc=1
        elif [ "$sentinel_pre" = "1" ]; then
            # Sentinel present and neither source owed (live
            # suppressed, no persisted baseline): explicit
            # unavailable-baseline outcome, no invented reload.
            # Checked-remove any stale marker, then a bogus
            # live snapshot (verified gone), and the sentinel
            # itself LAST, only once both are gone: deleting it
            # while a bogus live file remains would let the
            # next run apply that file as orphan-live.
            log_warn "Original live ALSA capture was unavailable for this install cycle and no persisted asound.state baseline exists; there is no original ALSA baseline to reapply — live mixer state is unchanged until reboot/login."
            cleanup_marker_removed=1
            cleanup_live_gone=1
            if [ -e "$marker_file" ] || [ -L "$marker_file" ]; then
                if ! sudo rm -f "$marker_file" 2> /dev/null; then
                    log_warn "Could not remove stale ALSA reapply marker $marker_file; remove it manually."
                    alsa_rc=1
                    cleanup_marker_removed=0
                elif { [ -e "$marker_file" ] || [ -L "$marker_file" ]; }; then
                    log_warn "Could not remove stale ALSA reapply marker $marker_file (still present after the removal attempt); remove it manually."
                    alsa_rc=1
                    cleanup_marker_removed=0
                fi
            fi
            if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                if ! sudo rm -f "$live_file" 2> /dev/null; then
                    log_warn "Could not remove stale live ALSA snapshot $live_file; remove it manually."
                    alsa_rc=1
                    cleanup_live_gone=0
                elif { [ -e "$live_file" ] || [ -L "$live_file" ]; }; then
                    log_warn "Could not remove stale live ALSA snapshot $live_file (still present after the removal attempt); remove it manually."
                    alsa_rc=1
                    cleanup_live_gone=0
                fi
            fi
            if [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; then
                if [ "$cleanup_marker_removed" != "1" ] || [ "$cleanup_live_gone" != "1" ]; then
                    log_warn "Keeping live-capture-unavailable record $sentinel_file until the stale marker and live snapshot are gone; a later --uninstall will remove it then — remove $sentinel_file manually only once $marker_file and $live_file are gone."
                    alsa_rc=1
                elif ! sudo rm -f "$sentinel_file" 2> /dev/null; then
                    log_warn "Could not remove live-capture-unavailable record $sentinel_file; remove it manually."
                    alsa_rc=1
                fi
            fi
        elif [ "$marker_pre" = "1" ] || [ "$marker_needed" = "1" ]; then
            # Marker owed (previous attempt, or written this run for
            # a corrupt/attributable pre-read), but nothing to
            # reapply: no live snapshot and no restored persisted
            # file.
            log_info "No live ALSA snapshot and no $ASOUND_STATE to reapply; removing stale pending-reapply marker $marker_file."
            cleanup_marker_removed=1
            cleanup_live_gone=1
            if ! sudo rm -f "$marker_file" 2> /dev/null; then
                log_warn "Could not remove stale ALSA reapply marker $marker_file; remove it manually."
                alsa_rc=1
                cleanup_marker_removed=0
            elif { [ -e "$marker_file" ] || [ -L "$marker_file" ]; }; then
                log_warn "Could not remove stale ALSA reapply marker $marker_file (still present after the removal attempt); remove it manually."
                alsa_rc=1
                cleanup_marker_removed=0
            fi
            if { [ -e "$live_file" ] || [ -L "$live_file" ]; } && [ "$live_file" != "$ASOUND_STATE" ]; then
                if ! sudo rm -f "$live_file" 2> /dev/null; then
                    log_warn "Could not remove stale live ALSA snapshot $live_file; remove it manually."
                    alsa_rc=1
                    cleanup_live_gone=0
                elif { [ -e "$live_file" ] || [ -L "$live_file" ]; }; then
                    log_warn "Could not remove stale live ALSA snapshot $live_file (still present after the removal attempt); remove it manually."
                    alsa_rc=1
                    cleanup_live_gone=0
                fi
            fi
            if [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; then
                if [ "$cleanup_marker_removed" != "1" ] || [ "$cleanup_live_gone" != "1" ]; then
                    log_warn "Keeping live-capture-unavailable record $sentinel_file until the stale marker and live snapshot are gone; remove $sentinel_file manually only once $marker_file and $live_file are gone."
                    alsa_rc=1
                elif ! sudo rm -f "$sentinel_file" 2> /dev/null; then
                    log_warn "Could not remove live-capture-unavailable record $sentinel_file; remove it manually."
                    alsa_rc=1
                fi
            fi
        elif [ "$pre_asound" = "false" ]; then
            log_info "asound.state did not exist before install and was removed; live mixer state is unchanged until reboot."
        elif [ "$pre_asound" = "corrupt" ]; then
            if [ "$alsa_uncertain" = "1" ]; then
                log_warn "$uncertain_warn"
            else
                log_info "asound.state record status unreadable (corrupt manifest?); skipping alsactl restore."
            fi
        else
            log_info "No asound.state record rolled back; skipping alsactl restore."
        fi
    fi
    # Extra cleanup for empty conf.d dirs that were never tracked (if user
    # manually created). Never remove the package-owned conf.d parent: only
    # the avs_* directories that this installer may have created.
    if [ "${DRY_RUN:-0}" != "1" ]; then
        for d in avs_ssm4567 avs_nau8825 avs_dmic avs_hdaudio; do
            sudo rmdir --ignore-fail-on-non-empty "$UCM_DST/conf.d/$d" 2> /dev/null || true
        done
    else
        log_dryrun "Would prune empty $UCM_DST/conf.d/avs_* if empty"
    fi
    # Restore the pre-install wpctl default sink (sidecar; handles its
    # own dry-run preview, keeps the sidecar on failure for retry).
    # A failed restore fails the uninstall rc honestly.
    restore_wpctl_default || restore_rc=1
    # Marker/sentinel persistence failures fail closed above
    # (gate aborts before rollback), so the final rc folds only
    # the restore/ALSA outcomes reached here.
    if [ "$restore_rc" -ne 0 ] || [ "$alsa_rc" -ne 0 ]; then
        rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        if [ "${DRY_RUN:-0}" != "1" ]; then
            log_success "Rollback complete."
        fi
    else
        log_warn "Rollback incomplete: the items above were deferred (see warnings); re-run --uninstall after resolving them (e.g. log in so the wpctl default can be restored)."
    fi
    return "$rc"
}

fix_ucm_fallbacks() {
    log_info "Creating UCM fallback symlinks (conf.d) ..."
    local fail=0
    # Map: conf.d subdir -> target Intel file
    declare -A MAP=(
        ["avs_ssm4567/Hewlett_Packard-Chell-1.0.conf"]="Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf"
        ["avs_ssm4567/AVS I2S SSM4567.conf"]="Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf"
        ["avs_ssm4567/avs_ssm4567.conf"]="Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf"
        ["avs_nau8825/Hewlett_Packard-Chell-1.0.conf"]="Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0.conf"
        ["avs_nau8825/AVS I2S NAU8825.conf"]="Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0.conf"
        ["avs_nau8825/avs_nau8825.conf"]="Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0.conf"
        ["avs_dmic/AVS DMIC.conf"]="Intel/avs/avs_dmic/DMIC-2ch.conf"
        ["avs_dmic/avs_dmic.conf"]="Intel/avs/avs_dmic/DMIC-2ch.conf"
        ["avs_dmic/Hewlett_Packard-Chell-1.0.conf"]="Intel/avs/avs_dmic/DMIC-2ch.conf"
    )
    # hdaudio is special: directory may not exist
    local hda_target="Intel/avs/hdaudioB0D2/hdaudioB0D2.conf"
    MAP["avs_hdaudio/AVS HDMI.conf"]="$hda_target"
    MAP["avs_hdaudio/avs_hdaudio.conf"]="$hda_target"
    MAP["avs_hdaudio/Hewlett_Packard-Chell-1.0.conf"]="$hda_target"

    for rel in "${!MAP[@]}"; do
        local target_rel="${MAP[$rel]}"
        local dst="$UCM_DST/conf.d/$rel"
        local src="../../$target_rel"
        local src_abs="$UCM_DST/$target_rel"
        if [ ! -f "$src_abs" ]; then
            log_warn "  Skipping $rel: source $src_abs not found in distro package"
            continue
        fi
        if [ -L "$dst" ] && [ "$(readlink "$dst" 2> /dev/null || true)" = "$src" ]; then
            if ! backup_file_manifest_aware "$dst" "audio"; then
                log_error "  Failed to back up $dst; not overwriting it"
                fail=1
                continue
            fi
        else
            # Package or user replaced our symlink/file since install:
            # refresh the backup so rollback restores the current file.
            if ! backup_file_manifest_aware "$dst" "audio" 1; then
                log_error "  Failed to back up $dst; not overwriting it"
                fail=1
                continue
            fi
        fi
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "ln -sf $src -> $dst"
        elif sudo mkdir -p "$(dirname "$dst")" && sudo ln -sf "$src" "$dst"; then
            log_success "  Linked: conf.d/$rel -> $src"
        else
            log_error "  Failed to link conf.d/$rel -> $src"
            fail=1
        fi
    done

    # Speaker/headset/mic fallbacks are required; HDMI is optional because
    # some AVS variants do not expose hdaudioB0D2.
    local required
    for required in \
        "Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf" \
        "Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0.conf" \
        "Intel/avs/avs_dmic/DMIC-2ch.conf"; do
        if [ ! -f "$UCM_DST/$required" ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "  Required UCM source missing (dry-run): $UCM_DST/$required"
            else
                log_error "  Required UCM source missing: $UCM_DST/$required"
                fail=1
            fi
        fi
    done
    return "$fail"
}

ucm_file_is_include_only() {
    # A legitimate Include-only UCM fragment has no PCM index. Empty or
    # truncated files are not legitimate and must fail --check.
    [ -s "$1" ] && grep -qE '^[[:space:]]*Include([.[:space:]]|$)' "$1" 2> /dev/null
}

check_ucm_pcm_index() {
    # Returns 0 only when every relevant UCM file matches the active kernel
    # numbering. Missing/unreadable/empty files and unexpected indices are
    # failures: a stale index is exactly the silent-speaker/missing-mic
    # regression.
    local mode f idx miss=0
    mode="$(avs_numbering_mode)"
    log_info "  AVS PCM numbering: $mode"
    while IFS= read -r f; do
        if [ ! -f "$f" ]; then
            log_warn "  Missing UCM file: $f"
            miss=1
            continue
        fi
        if [ ! -r "$f" ]; then
            log_warn "  Cannot read UCM file: $f"
            miss=1
            continue
        fi
        if [ ! -s "$f" ]; then
            log_warn "  Empty UCM file: $f"
            miss=1
            continue
        fi
        if ! grep -qE 'hw:\$\{CardId\},[0-9]+([^0-9]|$)' "$f" 2> /dev/null; then
            if ucm_file_is_include_only "$f"; then
                log_info "  Include-only UCM file (no literal PCM index): $f"
            else
                log_warn "  $f has no PCM index and is not a valid Include-only file"
                miss=1
            fi
            continue
        fi
        if [ "$mode" = "legacy" ]; then
            if grep -qE "$UCM_ZERO_INDEX_RE" "$f" 2> /dev/null; then
                log_warn "  $f uses hw:\${CardId},0 but legacy AVS numbering needs ,1/,2"
                log_warn "  Reinstall alsa-ucm-conf or disable obsolete_card_names before running --install"
                miss=1
            elif grep -qE "$UCM_STALE_INDEX_RE" "$f" 2> /dev/null; then
                log_success "  Legacy PCM index OK: $f"
            else
                log_warn "  $f has a PCM index but none is hw:\${CardId},1|,2"
                miss=1
            fi
            continue
        fi
        if grep -qE "$UCM_STALE_INDEX_RE" "$f" 2> /dev/null; then
            idx="$(ucm_pcm_index_of "$f")"
            log_warn "  $f still contains hw:\${CardId},${idx:-1|2} (needs fix - run with --install)"
            miss=1
        elif grep -qE "$UCM_ZERO_INDEX_RE" "$f" 2> /dev/null; then
            log_success "  PCM index OK (hw:\${CardId},0): $f"
        else
            log_warn "  $f has a PCM index but none is hw:\${CardId},0"
            miss=1
        fi
    done < <(ucm_pcm_files)
    return "$miss"
}

ssm4567_is_canonical_uint() {
    local LC_ALL=C
    [[ "${1:-}" =~ ^(0|[1-9][0-9]*)$ ]]
}

ssm4567_master_live_value() {
    # Print the live Left/Right Master Playback Volume value on SSM4567.
    # Optional $2 specifies an already-resolved ALSA card ID; when omitted,
    # resolves via avs_resolve_card_id ssm4567.
    # Returns:
    #   0: stdout is a single canonical non-negative integer (0 or [1-9][0-9]*)
    #   1: amixer unavailable or card SSM4567 confirmed absent
    #   2: card table unreadable/ambiguous, amixer info/cget failed, or empty output
    #   3: invalid side/card_id, missing/multiple ': values=' lines, or malformed value
    # Stdout is always empty when returning non-zero.
    local LC_ALL=C side="${1:-}" card_id="${2:-}" resolve_rc=0 cget_out="" cget_rc=0 line="" rhs="" val="" count=0
    case "$side" in
        Left | Right) ;;
        *) return 3 ;;
    esac
    command -v amixer > /dev/null 2>&1 || return 1
    if [ -z "$card_id" ]; then
        card_id="$(avs_resolve_card_id ssm4567)" || resolve_rc=$?
        case "$resolve_rc" in
            0) ;;
            1) return 1 ;;
            *) return 2 ;;
        esac
    elif ! avs_is_valid_card_id "$card_id"; then
        return 3
    fi
    LC_ALL=C amixer -c"$card_id" info > /dev/null 2>&1 || return 2
    cget_out="$(LC_ALL=C amixer -c"$card_id" cget name="$side Master Playback Volume" 2> /dev/null)" || cget_rc=$?
    if [ "$cget_rc" -ne 0 ] || [ -z "$cget_out" ]; then
        return 2
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*:[[:space:]]*values=(.*)$ ]]; then
            count=$((count + 1))
            rhs="${BASH_REMATCH[1]}"
            rhs="${rhs%"${rhs##*[![:space:]]}"}"
            val="$rhs"
        fi
    done <<< "$cget_out"
    if [ "$count" -ne 1 ]; then
        return 3
    fi
    if ssm4567_is_canonical_uint "$val"; then
        printf '%s\n' "$val"
        return 0
    fi
    return 3
}

ssm4567_dsp_parse_values() {
    # Parse `amixer cget name='DSP Volume'` output strictly.
    # Returns:
    #   0: valid, all comma-separated canonical unsigned integers > 0
    #   1: valid, at least one element is literal 0 (muted)
    #   2: missing/multiple ': values=' lines, empty, trailing comma, or
    #      any non-canonical element (e.g. leading zero like 00)
    local LC_ALL=C raw="${1:-}" line="" rhs="" count=0 bad=0 muted=0 elem=""
    local -a elems=()
    [ -n "$raw" ] || return 2
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*:[[:space:]]*values=(.*)$ ]]; then
            count=$((count + 1))
            rhs="${BASH_REMATCH[1]}"
            rhs="${rhs%"${rhs##*[![:space:]]}"}"
        fi
    done <<< "$raw"
    if [ "$count" -ne 1 ] || [ -z "$rhs" ] || [[ "$rhs" == *, ]]; then
        return 2
    fi
    IFS=',' read -r -a elems <<< "$rhs"
    for elem in "${elems[@]}"; do
        if ! ssm4567_is_canonical_uint "$elem"; then
            bad=1
            break
        fi
        if [ "$elem" = "0" ]; then
            muted=1
        fi
    done
    [ "$bad" -eq 0 ] || return 2
    [ "$muted" -eq 0 ] || return 1
    return 0
}

# Emit paired "<level>\n<message>" lines (level: ok|info|warn) for the live
# SSM4567 mixer checks so --check and diagnose-audio.sh [5/6] stay aligned.
# Optional $1 specifies an already-resolved ALSA card ID; when omitted,
# resolves via avs_resolve_card_id ssm4567.
ssm4567_live_mixer_report() {
    local LC_ALL=C card_id="${1:-}" resolve_rc=0 label="SSM4567"
    local dsp_out="" dsp_rc=0 dsp_parse_rc=0 master_side="" master_val="" master_rc=0
    if ! command -v amixer > /dev/null 2>&1; then
        printf '%s\n%s\n' "warn" "amixer not available; cannot verify SSM4567 live mixer values"
        return 0
    fi
    if [ -z "$card_id" ]; then
        card_id="$(avs_resolve_card_id ssm4567)" || resolve_rc=$?
        case "$resolve_rc" in
            0) ;;
            1)
                printf '%s\n%s\n' "warn" "Card SSM4567 not present; cannot verify DSP Volume or Master Playback Volume"
                return 0
                ;;
            2)
                printf '%s\n%s\n' "warn" "Cannot read ALSA card table to identify SSM4567; cannot verify DSP Volume or Master Playback Volume"
                return 0
                ;;
            *)
                printf '%s\n%s\n' "warn" "Card SSM4567 identity is ambiguous or inconsistent; cannot verify DSP Volume or Master Playback Volume"
                return 0
                ;;
        esac
    elif ! avs_is_valid_card_id "$card_id"; then
        printf '%s\n%s\n' "warn" "Card SSM4567 identity is invalid; cannot verify DSP Volume or Master Playback Volume"
        return 0
    fi
    label="$(avs_ssm4567_label "$card_id")"
    if ! LC_ALL=C amixer -c"$card_id" info > /dev/null 2>&1; then
        printf '%s\n%s\n' "warn" "Cannot query mixer for $label ('amixer -c$card_id info' failed); cannot verify DSP Volume or Master Playback Volume"
        return 0
    fi
    dsp_out="$(LC_ALL=C amixer -c"$card_id" cget name='DSP Volume' 2> /dev/null)" || dsp_rc=$?
    if [ "$dsp_rc" -ne 0 ] || [ -z "$dsp_out" ]; then
        printf '%s\n%s\n' "warn" "Cannot verify DSP Volume on $label (control missing or read failed)"
    else
        dsp_parse_rc=0
        ssm4567_dsp_parse_values "$dsp_out" || dsp_parse_rc=$?
        case "$dsp_parse_rc" in
            0) printf '%s\n%s\n' "ok" "$label DSP Volume non-zero" ;;
            1) printf '%s\n%s\n' "warn" "$label DSP Volume is 0 (muted) - run install-audio.sh to unmute" ;;
            *) printf '%s\n%s\n' "warn" "Cannot verify DSP Volume on $label (unexpected value format)" ;;
        esac
    fi
    for master_side in Left Right; do
        master_val=""
        master_rc=0
        master_val="$(ssm4567_master_live_value "$master_side" "$card_id")" || master_rc=$?
        case "$master_rc" in
            0)
                if [ "${#master_val}" -gt 9 ] || [ "$master_val" -gt 191 ]; then
                    if [ "$master_val" = "255" ]; then
                        printf '%s\n%s\n' "warn" "$label $master_side Master Playback Volume is 255 (+24 dB, near full-scale) — re-run install-audio.sh --install to set 191"
                    else
                        printf '%s\n%s\n' "warn" "$label $master_side Master Playback Volume is $master_val (above 191 / 0 dB target)"
                    fi
                elif [ "$master_val" = "191" ]; then
                    printf '%s\n%s\n' "ok" "$label $master_side Master Playback Volume is 191 (0 dB)"
                elif [ "$master_val" = "0" ]; then
                    printf '%s\n%s\n' "info" "$label $master_side Master Playback Volume is 0 (muted)"
                else
                    printf '%s\n%s\n' "ok" "$label $master_side Master Playback Volume is $master_val (below 191 / 0 dB target)"
                fi
                ;;
            1)
                printf '%s\n%s\n' "warn" "Card $label not present; cannot verify $master_side Master Playback Volume"
                ;;
            2)
                printf '%s\n%s\n' "warn" "Cannot verify $label $master_side Master Playback Volume (control missing or read failed)"
                ;;
            3)
                printf '%s\n%s\n' "warn" "$label $master_side Master Playback Volume has an unexpected/unparseable value format"
                ;;
            *)
                printf '%s\n%s\n' "warn" "Cannot verify $label $master_side Master Playback Volume (unexpected error)"
                ;;
        esac
    done
    return 0
}

check_ucm_ssm4567_bootsequence() {
    # Returns 0 only when every active top-level Left/Right Master
    # BootSequence value is strictly 191. Any file guard issue, binary
    # content, malformed syntax/value, missing side, stale 255, or parser
    # error returns 1 so --check fails closed.
    local f inspect_out status="" sides="" detail="" msg=""
    f="$(ucm_ssm4567_bootsequence_file)"
    inspect_out="$(ssm4567_bootsequence_inspect "$f")"
    {
        IFS= read -r status || true
        IFS= read -r sides || true
        IFS= read -r detail || true
    } <<< "$inspect_out"
    msg="$(ssm4567_bootsequence_message "$status" "$sides" "$detail" "$f")"
    if [ "$status" = "ok" ]; then
        log_success "  $msg"
        return 0
    fi
    log_warn "  $msg"
    return 1
}

fix_ucm_pcm_index() {
    local mode f fail=0
    mode="$(avs_numbering_mode)"
    if [ "$mode" = "legacy" ]; then
        log_info "Legacy AVS PCM numbering detected; keeping ,1/,2 UCM indices (no rewrite)."
        while IFS= read -r f; do
            if [ ! -f "$f" ]; then
                log_warn "  Missing UCM file: $f"
                [ "${DRY_RUN:-0}" != "1" ] && fail=1
                continue
            fi
            if [ ! -r "$f" ]; then
                log_warn "  Cannot read UCM file: $f"
                [ "${DRY_RUN:-0}" != "1" ] && fail=1
                continue
            fi
            if [ ! -s "$f" ]; then
                log_warn "  Empty UCM file: $f"
                [ "${DRY_RUN:-0}" != "1" ] && fail=1
                continue
            fi
            if ! grep -qE 'hw:\$\{CardId\},[0-9]+([^0-9]|$)' "$f" 2> /dev/null; then
                if ucm_file_is_include_only "$f"; then
                    log_info "  Include-only UCM file (no rewrite): $f"
                else
                    log_warn "  $f has no PCM index and is not a valid Include-only file"
                    [ "${DRY_RUN:-0}" != "1" ] && fail=1
                fi
                continue
            fi
            if grep -qE "$UCM_ZERO_INDEX_RE" "$f" 2> /dev/null; then
                log_warn "  $f is patched to hw:\${CardId},0 but legacy numbering is active"
                log_warn "  Reinstall alsa-ucm-conf (or disable obsolete_card_names) before using this installer"
                [ "${DRY_RUN:-0}" != "1" ] && fail=1
            elif grep -qE "$UCM_STALE_INDEX_RE" "$f" 2> /dev/null; then
                log_success "  Legacy PCM index OK: $f"
            else
                log_warn "  $f has a PCM index but none is hw:\${CardId},1|,2"
                fail=1
            fi
        done < <(ucm_pcm_files)
        return "$fail"
    fi
    log_info "Fixing UCM PCM indices (hw:\${CardId},1|,2 -> hw:\${CardId},0) ..."
    while IFS= read -r f; do
        if [ ! -f "$f" ]; then
            log_warn "  Missing UCM file: $f"
            [ "${DRY_RUN:-0}" != "1" ] && fail=1
            continue
        fi
        if [ ! -r "$f" ]; then
            log_warn "  Cannot read UCM file: $f"
            [ "${DRY_RUN:-0}" != "1" ] && fail=1
            continue
        fi
        if [ ! -s "$f" ]; then
            log_warn "  Empty UCM file: $f"
            [ "${DRY_RUN:-0}" != "1" ] && fail=1
            continue
        fi
        if ! grep -qE 'hw:\$\{CardId\},[0-9]+([^0-9]|$)' "$f" 2> /dev/null; then
            if ucm_file_is_include_only "$f"; then
                log_info "  Include-only UCM file (no rewrite): $f"
            else
                log_warn "  $f has no PCM index and is not a valid Include-only file"
                [ "${DRY_RUN:-0}" != "1" ] && fail=1
            fi
            continue
        fi
        # Boundary required: ,10/,12/,20 are multi-digit indices, not ,1/,2.
        if grep -qE "$UCM_STALE_INDEX_RE" "$f" 2> /dev/null; then
            if ! backup_file_manifest_aware "$f" "audio" 1; then
                log_error "  Failed to back up $f; not modifying it"
                fail=1
                continue
            fi
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "sed -i -e 's/hw:\${CardId},\([12]\)\([^0-9]\)/hw:\${CardId},0\2/g' -e 's/hw:\${CardId},\([12]\)\$/hw:\${CardId},0/' $(printf '%q' "$f")"
            elif sudo sed -i \
                -e 's/hw:${CardId},\([12]\)\([^0-9]\)/hw:${CardId},0\2/g' \
                -e 's/hw:${CardId},\([12]\)$/hw:${CardId},0/' "$f"; then
                log_success "  Fixed PCM index: $f"
            else
                log_error "  Failed to rewrite PCM index in $f"
                fail=1
            fi
        elif grep -qE "$UCM_ZERO_INDEX_RE" "$f" 2> /dev/null; then
            log_info "  PCM index already correct: $f"
        else
            log_warn "  $f has a PCM index but none is hw:\${CardId},0"
            [ "${DRY_RUN:-0}" != "1" ] && fail=1
        fi
    done < <(ucm_pcm_files)
    return "$fail"
}

fix_ucm_ssm4567_bootsequence() {
    # The SSM4567 BootSequence applies Left/Right Master = 255 (+24 dB)
    # on initial card setup / alsactl init when saved state is absent or
    # re-initialized (persisted into asound.state), undoing the live 191
    # set by fix_mixers(). Patch the stock file to 191 persistently with
    # atomic staging and a manifest-aware backup in both AVS numbering
    # modes; PCM indices are handled separately by fix_ucm_pcm_index().
    local f inspect_out status="" sides="" detail="" msg=""
    local bpath="" rec_rc=0 track_rc=0 cmp_rc=0
    local cur_pkg="" cur_pkg_rc=0 pre_pkg="" pre_pkg_rc=0 post_pkg="" post_pkg_rc=0
    local rec_pkg="" rec_pkg_rc=0 ship_rc=0
    local dir="" base="" tmp="" src_fp="" cur_fp=""
    local staged_out="" staged_status="" staged_sides="" staged_detail="" staged_msg=""
    local post_out="" post_status="" post_sides="" post_detail="" post_msg="" rb="" rb_rc=0
    f="$(ucm_ssm4567_bootsequence_file)"
    log_info "Fixing SSM4567 BootSequence Master Playback Volume (255 -> 191) ..."
    inspect_out="$(ssm4567_bootsequence_inspect "$f")"
    {
        IFS= read -r status || true
        IFS= read -r sides || true
        IFS= read -r detail || true
    } <<< "$inspect_out"
    msg="$(ssm4567_bootsequence_message "$status" "$sides" "$detail" "$f")"

    if [ "$status" = "ok" ]; then
        bpath="$(manifest_recorded_backup "$f" require-original)" || rec_rc=$?
        case "$rec_rc" in
            1)
                manifest_has_target "$f" || track_rc=$?
                case "$track_rc" in
                    1)
                        log_info "  SSM4567 BootSequence Master Playback Volume already correct (191): $f"
                        return 0
                        ;;
                    0)
                        log_warn "  Legacy manifest record tracks $f without a recorded backup_path; cannot verify whether it was replaced with native 191"
                        [ "${DRY_RUN:-0}" != "1" ] && return 1
                        return 0
                        ;;
                    *)
                        log_warn "  Cannot verify manifest tracking state for $f (manifest corrupt or untrusted)"
                        [ "${DRY_RUN:-0}" != "1" ] && return 1
                        return 0
                        ;;
                esac
                ;;
            0)
                if [ -z "$bpath" ]; then
                    log_warn "  Manifest returned an empty backup path for $f; refusing to trust it"
                    [ "${DRY_RUN:-0}" != "1" ] && return 1
                    return 0
                fi
                ssm4567_bootsequence_compare_backup "$f" "$bpath" || cmp_rc=$?
                case "$cmp_rc" in
                    0)
                        rec_pkg="$(ssm4567_bootsequence_manifest_get_pkg_id "$f")" || rec_pkg_rc=$?
                        if [ "$rec_pkg_rc" -eq 1 ]; then
                            log_warn "  Install manifest disappeared before package provenance could be verified for $f"
                            [ "${DRY_RUN:-0}" != "1" ] && return 1
                            return 0
                        elif [ "$rec_pkg_rc" -ne 0 ]; then
                            log_warn "  Cannot verify recorded package provenance for $f (manifest corrupt or unreadable)"
                            [ "${DRY_RUN:-0}" != "1" ] && return 1
                            return 0
                        fi
                        cur_pkg="$(ssm4567_bootsequence_pkg_id "$f")" || cur_pkg_rc=$?
                        if [ -n "$rec_pkg" ]; then
                            if [ "$cur_pkg_rc" -eq 0 ] && [ -n "$cur_pkg" ]; then
                                if [ "$cur_pkg" != "$rec_pkg" ]; then
                                    local expected_fp=""
                                    if [ "${DRY_RUN:-0}" != "1" ]; then
                                        expected_fp="$(ssm4567_bootsequence_fingerprint "$f")" || expected_fp=""
                                        if [ -z "$expected_fp" ]; then
                                            log_warn "  Failed to fingerprint $f before checking shipped package content for $cur_pkg; refusing to refresh backup baseline or stamp provenance"
                                            return 1
                                        fi
                                    fi
                                    ship_rc=0
                                    ssm4567_bootsequence_pkg_matches_shipped "$f" "$cur_pkg" || ship_rc=$?
                                    case "$ship_rc" in
                                        0)
                                            ssm4567_bootsequence_refresh_baseline "$f" "$cur_pkg" "$cur_pkg_rc" \
                                                "Tracked $f package provenance changed (${rec_pkg} -> ${cur_pkg}) and matches shipped package content while already at 191; refreshing backup baseline so --uninstall preserves the current package file instead of restoring an outdated backup" \
                                                "$expected_fp" \
                                                || return 1
                                            return 0
                                            ;;
                                        1)
                                            log_warn "  Tracked $f package provenance changed (${rec_pkg} -> ${cur_pkg}), but live file does NOT match shipped content for $cur_pkg (e.g., version-only bump or preserved local patch); keeping existing backup baseline and provenance ($rec_pkg) — do NOT run --uninstall directly until you verify or reinstall alsa-ucm-conf"
                                            return 0
                                            ;;
                                        *)
                                            log_warn "  Tracked $f package provenance changed (${rec_pkg} -> ${cur_pkg}), but shipped content for $cur_pkg could not be verified (indeterminate); keeping existing backup baseline and provenance ($rec_pkg) — do NOT run --uninstall directly until you verify package integrity or reinstall alsa-ucm-conf"
                                            return 0
                                            ;;
                                    esac
                                fi
                            elif [ "$cur_pkg_rc" -eq 1 ]; then
                                log_warn "  No package currently owns tracked $f (recorded $rec_pkg); leaving existing backup baseline and provenance unchanged — do NOT run --uninstall directly until you verify the file origin or reinstall alsa-ucm-conf"
                                return 0
                            else
                                log_warn "  Cannot verify current package ownership for tracked $f (recorded $rec_pkg, rc=$cur_pkg_rc); leaving existing backup baseline and provenance unchanged — do NOT run --uninstall directly until package database/tooling is healthy and verified"
                                return 0
                            fi
                        elif [ "$cur_pkg_rc" -eq 0 ] && [ -n "$cur_pkg" ]; then
                            local expected_fp="" stamp_fp=""
                            if [ "${DRY_RUN:-0}" != "1" ]; then
                                expected_fp="$(ssm4567_bootsequence_fingerprint "$f")" || expected_fp=""
                                if [ -z "$expected_fp" ]; then
                                    log_warn "  Failed to fingerprint $f before checking shipped package content for $cur_pkg; refusing to refresh backup baseline or stamp provenance"
                                    return 1
                                fi
                            fi
                            ship_rc=0
                            ssm4567_bootsequence_pkg_matches_shipped "$f" "$cur_pkg" || ship_rc=$?
                            case "$ship_rc" in
                                0)
                                    ssm4567_bootsequence_refresh_baseline "$f" "$cur_pkg" "$cur_pkg_rc" \
                                        "Tracked $f matches unmodified distro package file ($cur_pkg) while already at 191 (pre-provenance record); refreshing backup baseline so --uninstall preserves the package file instead of restoring an outdated backup" \
                                        "$expected_fp" \
                                        || return 1
                                    return 0
                                    ;;
                                1)
                                    if [ "${DRY_RUN:-0}" != "1" ]; then
                                        stamp_fp="$(ssm4567_bootsequence_fingerprint "$f")" || stamp_fp=""
                                        if [ -z "$stamp_fp" ] || [ "$stamp_fp" != "$expected_fp" ]; then
                                            log_warn "  $f changed between package-content verification and provenance stamp; leaving record pre-provenance"
                                            return 1
                                        fi
                                        if ! ssm4567_bootsequence_manifest_set_pkg_id "$f" "$cur_pkg"; then
                                            log_error "  Failed to record bootsequence_pkg_id ($cur_pkg) for $f in manifest"
                                            return 1
                                        fi
                                    fi
                                    ;;
                                *)
                                    log_warn "  Could not verify whether tracked $f matches shipped file for $cur_pkg (indeterminate); leaving record pre-provenance — do NOT run --uninstall directly until you verify package integrity or reinstall alsa-ucm-conf"
                                    return 0
                                    ;;
                            esac
                        elif [ "$cur_pkg_rc" -eq 1 ]; then
                            log_warn "  No package currently owns tracked $f while record is pre-provenance; baseline cannot be confirmed — do NOT run --uninstall directly if this is a native-191 upgrade (verify origin or reinstall alsa-ucm-conf)"
                            return 0
                        else
                            log_warn "  Cannot verify current package ownership for tracked $f while record is pre-provenance (rc=$cur_pkg_rc); baseline cannot be confirmed — do NOT run --uninstall directly until you verify package integrity or reinstall alsa-ucm-conf"
                            return 0
                        fi
                        log_info "  SSM4567 BootSequence Master Playback Volume already correct (191): $f"
                        return 0
                        ;;
                    1)
                        cur_pkg="$(ssm4567_bootsequence_pkg_id "$f")" || cur_pkg_rc=$?
                        ssm4567_bootsequence_refresh_baseline "$f" "$cur_pkg" "$cur_pkg_rc" \
                            "Tracked $f changed externally while already at 191; refreshing backup baseline so --uninstall preserves the current file instead of restoring an outdated backup" \
                            || return 1
                        return 0
                        ;;
                    2)
                        log_warn "  Recorded backup $bpath for $f is missing, a symlink, or not a regular file; cannot verify whether $f changed"
                        [ "${DRY_RUN:-0}" != "1" ] && return 1
                        return 0
                        ;;
                    3)
                        log_warn "  $f or its recorded backup $bpath is unreadable; cannot verify whether $f changed"
                        [ "${DRY_RUN:-0}" != "1" ] && return 1
                        return 0
                        ;;
                    5)
                        log_warn "  Recorded backup $bpath for $f is empty, binary, malformed, or corrupt; refusing to re-baseline over it"
                        [ "${DRY_RUN:-0}" != "1" ] && return 1
                        return 0
                        ;;
                    *)
                        log_warn "  Failed to compare $f against recorded backup $bpath"
                        [ "${DRY_RUN:-0}" != "1" ] && return 1
                        return 0
                        ;;
                esac
                ;;
            *)
                log_warn "  Cannot verify manifest backup record for $f (manifest corrupt, untrusted, or legacy record lacks a confined backup)"
                [ "${DRY_RUN:-0}" != "1" ] && return 1
                return 0
                ;;
        esac
    fi

    if [ "$status" != "stale" ]; then
        log_warn "  $msg"
        log_warn "  Not modifying $f"
        if [ "${DRY_RUN:-0}" != "1" ]; then
            return 1
        fi
        return 0
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        if ! manifest_validate > /dev/null 2>&1; then
            log_warn "  Install manifest is corrupt or unreadable; dry-run preview only — a real install would abort before rewriting $f"
        fi
        log_dryrun "Would rewrite top-level BootSequence ${sides} Master Playback Volume 255 -> 191 in $(printf '%q' "$f") (stage, verify, back up, atomically replace)"
        return 0
    fi

    dir="$(dirname -- "$f")"
    base="$(basename -- "$f")"
    pre_pkg="$(ssm4567_bootsequence_pkg_id "$f")" || pre_pkg_rc=$?
    if ! (
        cleanup_tmp() {
            if [ -n "$tmp" ]; then
                sudo rm -f -- "$tmp" || true
                tmp=""
            fi
        }
        trap cleanup_tmp EXIT
        trap 'cleanup_tmp; exit 130' INT
        trap 'cleanup_tmp; exit 143' TERM
        trap 'cleanup_tmp; exit 129' HUP

        if ! tmp="$(sudo mktemp -- "$dir/.${base}.tmp.XXXXXX")" || [ -z "$tmp" ]; then
            log_error "  Failed to stage temporary file in $dir for $f; backup and target left untouched"
            exit 1
        fi
        if ! src_fp="$(sudo python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" transform "$f" "$tmp")" || [ -z "$src_fp" ]; then
            log_error "  Failed to stage patched BootSequence output for $f; backup and target left untouched"
            exit 1
        fi
        if [ -r "$tmp" ]; then
            staged_out="$(ssm4567_bootsequence_inspect "$tmp")"
        else
            staged_out="$(sudo python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" inspect "$tmp" 2> /dev/null || printf 'error\n\nstaged file unreadable\n')"
        fi
        {
            IFS= read -r staged_status || true
            IFS= read -r staged_sides || true
            IFS= read -r staged_detail || true
        } <<< "$staged_out"
        if [ "$staged_status" != "ok" ]; then
            staged_msg="$(ssm4567_bootsequence_message "$staged_status" "$staged_sides" "$staged_detail" "$tmp")"
            log_error "  Staged BootSequence output failed verification ($staged_msg); backup and target left untouched"
            exit 1
        fi
        if ! cur_fp="$(sudo python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" fingerprint "$f" 2> /dev/null)" || [ "$cur_fp" != "$src_fp" ]; then
            log_error "  $f changed while staging; aborting without backup or replacement"
            exit 1
        fi
        if ! backup_file_manifest_aware "$f" "audio" 1; then
            log_error "  Failed to back up $f; not modifying it"
            exit 1
        fi
        if ! cur_fp="$(sudo python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" fingerprint "$f" 2> /dev/null)" || [ "$cur_fp" != "$src_fp" ]; then
            log_error "  $f changed during backup; aborting replacement (backup already recorded by backup_file_manifest_aware)"
            exit 1
        fi
        if ! sudo mv -fT -- "$tmp" "$f"; then
            log_error "  Failed to atomically replace $f with staged BootSequence output (backup already recorded by backup_file_manifest_aware)"
            exit 1
        fi
        tmp=""
        sudo python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" fsync-dir "$dir" 2> /dev/null || true
    ); then
        return 1
    fi

    if [ -r "$f" ]; then
        post_out="$(ssm4567_bootsequence_inspect "$f")"
    else
        post_out="$(sudo python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" inspect "$f" 2> /dev/null || printf 'error\n\nunreadable\n')"
    fi
    {
        IFS= read -r post_status || true
        IFS= read -r post_sides || true
        IFS= read -r post_detail || true
    } <<< "$post_out"
    if [ "$post_status" != "ok" ]; then
        if [ "$post_status" = "stale" ]; then
            post_msg="SSM4567 UCM BootSequence still sets ${post_sides:-Left/Right} Master Playback Volume to 255 in $f"
        else
            post_msg="$(ssm4567_bootsequence_message "$post_status" "$post_sides" "$post_detail" "$f")"
        fi
        rb="$(manifest_recorded_backup "$f")" || rb_rc=$?
        if [ "$rb_rc" -eq 0 ] && [ -n "$rb" ]; then
            log_error "  Post-write verification failed for $f: $post_msg (backup recorded at $rb; run --uninstall to roll back)"
        else
            log_error "  Post-write verification failed for $f: $post_msg (run --uninstall to roll back)"
        fi
        return 1
    fi
    post_pkg="$(ssm4567_bootsequence_pkg_id "$f")" || post_pkg_rc=$?
    if [ "$post_pkg_rc" -ne "$pre_pkg_rc" ] || [ "$post_pkg" != "$pre_pkg" ]; then
        log_error "  Package ownership for $f changed while patching (${pre_pkg:-rc=$pre_pkg_rc} -> ${post_pkg:-rc=$post_pkg_rc}); not recording bootsequence_pkg_id (backup already recorded)"
        return 1
    fi
    if [ "$pre_pkg_rc" -eq 0 ] && [ -n "$pre_pkg" ]; then
        if ! ssm4567_bootsequence_manifest_set_pkg_id "$f" "$pre_pkg"; then
            log_error "  Failed to update bootsequence_pkg_id in manifest for $f"
            return 1
        fi
    fi
    log_success "  Fixed SSM4567 BootSequence Master Playback Volume: $f"
    return 0
}

snapshot_alsa_live_state() {
    # Capture the CURRENT live mixer controls to the independent live
    # snapshot (`sudo alsactl -f <live> store`) before install mutates
    # them. The persisted $ASOUND_STATE snapshot (snapshot_asound_state,
    # which runs first and remains the authoritative abort-gate) can be
    # stale vs unsaved live tweaks — or absent while live controls
    # exist — so uninstall prefers this file when reapplying.
    # Best-effort: first non-empty snapshot wins (a reinstall must not
    # overwrite the pre-install live state with install-mutated
    # controls), UNLESS the non-empty file is a stale leftover from a
    # completed previous cycle: the pre-read (captured by
    # snapshot_asound_state BEFORE backup_file_manifest_aware writes
    # this cycle's record, or read here for direct callers) shows no
    # asound record at all (state=absent) AND no pending-reapply
    # marker exists — then no cycle is in progress, so warn, remove
    # the stale file and recapture. An attributable record present
    # or a marker present means a cycle IS in progress: first-wins
    # keep. A corrupt pre-read also keeps (conservative: staleness
    # cannot be proven). An EMPTY leftover file (failed partial
    # store) is removed and retried once on a fresh cycle. A capture
    # failure warns and CONTINUES — uninstall then falls back to
    # the persisted-file snapshot — and records the unavailable
    # outcome in the live-capture-unavailable sentinel. Failure to persist that outcome aborts install.
    # Recapture gate: with live absent/empty, ANY cycle evidence
    # (sentinel, marker, attributable asound record, corrupt
    # pre-read) forbids capturing — the live controls may already
    # be install-mutated, and promoting them would make uninstall
    # reapply the mutation. The sole exception is a stale context
    # (pre-read absent, no marker, not corrupt): artifacts then
    # belong to a completed cycle, so a sentinel alone is stale
    # and cleared before a fresh capture. Capture is therefore
    # allowed only for a fresh cycle. This store is read-only
    # w.r.t. the running system (it writes only backup-dir files),
    # so it runs after the persisted snapshot's abort checks,
    # still before any mutation. Dry-run previews only: no
    # alsactl call, no file.
    local live_file marker_file sentinel_file pre_state="${1:-}" pre_attr="${2:-}" marker_present=0 sentinel_present=0 live_nonempty=0 cycle_evidence=0 stale_context=0 sentinel_clear_failed=0
    live_file="$(alsa_live_snapshot_path)"
    marker_file="$(alsa_reapply_pending_path)"
    sentinel_file="$(alsa_live_capture_unavailable_path)"
    # Passed pre-read wins (snapshot_asound_state captured it
    # BEFORE the aware writer created this cycle's record);
    # direct callers with no args re-read here — in ALL branches,
    # since the gate needs it even when no live file exists.
    if [ -z "$pre_state" ] || [ -z "$pre_attr" ]; then
        read -r pre_state pre_attr <<< "$(manifest_asound_pre_read "$ASOUND_STATE" | cut -d ' ' -f 1,2)"
    fi
    if [ -e "$marker_file" ] || [ -L "$marker_file" ]; then
        marker_present=1
    fi
    if [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; then
        sentinel_present=1
    fi
    if [ -s "$live_file" ]; then
        live_nonempty=1
    fi
    if [ "$marker_present" = "1" ] || [ "$sentinel_present" = "1" ] || [ "$live_nonempty" = "1" ] || { { [ "$pre_state" = "true" ] || [ "$pre_state" = "false" ]; } && [ "$pre_attr" = "true" ]; } || [ "$pre_state" = "corrupt" ]; then
        cycle_evidence=1
    fi
    if [ "$pre_state" = "absent" ] && [ "$marker_present" != "1" ]; then
        stale_context=1
    fi
    if [ "$live_nonempty" = "1" ]; then
        if [ "$stale_context" != "1" ]; then
            audio_sync_snapshot "$live_file" || return 1
            log_info "Keeping first live ALSA mixer snapshot: $live_file"
            return 0
        fi
        # Stale leftover from a completed cycle: remove it (and
        # any stale sentinel) and recapture below instead of
        # first-wins keeping it.
        if [ "${DRY_RUN:-0}" = "1" ]; then
            local stale_sentinel_suffix=""
            if [ "$sentinel_present" = "1" ]; then
                stale_sentinel_suffix="; would remove live-capture-unavailable record $sentinel_file"
            fi
            log_dryrun "Would remove stale ALSA live snapshot $live_file and recapture live mixer state$stale_sentinel_suffix"
            return 0
        fi
        if ! sudo rm -f "$live_file" 2> /dev/null; then
            log_warn "Could not remove stale ALSA live snapshot $live_file; attempting to recapture live mixer state anyway (a successful store overwrites it)."
        else
            log_warn "Stale ALSA live snapshot $live_file was left over from a completed install cycle (no asound record and no pending-reapply marker); removing it and recapturing the current live mixer state."
        fi
        if [ "$sentinel_present" = "1" ]; then
            if ! sudo rm -f "$sentinel_file" 2> /dev/null; then
                sentinel_clear_failed=1
                log_warn "Could not remove stale live-capture-unavailable record $sentinel_file; attempting to recapture live mixer state anyway."
            else
                log_info "Removed stale live-capture-unavailable record $sentinel_file."
                sentinel_present=0
            fi
        fi
    elif [ "$cycle_evidence" = "1" ] && [ "$stale_context" != "1" ]; then
        # Live absent/empty but a cycle is already in progress (or
        # corruption prevents proving otherwise): NEVER recapture —
        # the live controls may already be install-mutated, and
        # promoting them to the "preinstall" snapshot would make
        # uninstall reapply the mutation. Record the unavailable
        # outcome durably (sentinel) and keep the persisted
        # fallback. Deliberately conservative even when a previous
        # install aborted before any mixer mutation: there is no
        # durable proof the mixer was untouched (recover via
        # --uninstall; a fresh --install then recaptures cleanly).
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Would retain the original live-capture outcome (unavailable) and not recapture live mixer state"
            return 0
        fi
        log_warn "Original live ALSA capture is unavailable for this install cycle; retaining the persisted-file fallback and not recapturing mutated live controls."
        alsa_write_live_capture_unavailable "live capture already unavailable for this install cycle (cycle evidence present); recapture forbidden" || return 1
        if [ -e "$live_file" ] || [ -L "$live_file" ]; then
            sudo rm -f "$live_file" 2> /dev/null || true
        fi
        return 0
    elif [ "$sentinel_present" = "1" ]; then
        # Stale sentinel only (stale context, above): no cycle is
        # in progress, so clear it and capture fresh below.
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Would remove stale live-capture-unavailable record $sentinel_file and recapture live mixer state"
            return 0
        fi
        if ! sudo rm -f "$sentinel_file" 2> /dev/null; then
            sentinel_clear_failed=1
            log_warn "Could not remove stale live-capture-unavailable record $sentinel_file; attempting to recapture live mixer state anyway."
        else
            log_warn "Stale live-capture-unavailable record $sentinel_file was left over from a completed install cycle (no asound record and no pending-reapply marker); removing it and recapturing the current live mixer state."
            sentinel_present=0
        fi
    fi
    # Fresh capture (or a stale-leftover recapture falling
    # through): an EMPTY leftover live file is removed + retried.
    if [ -e "$live_file" ] || [ -L "$live_file" ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Would remove empty ALSA live snapshot $live_file and recapture live mixer state"
            return 0
        fi
        if ! sudo rm -f "$live_file" 2> /dev/null; then
            log_warn "Could not capture live mixer state to $live_file (empty leftover could not be removed); uninstall will fall back to the persisted-file snapshot; recording this live-capture outcome for the current install cycle — later reinstalls will not recapture already-mutated live controls."
            alsa_write_live_capture_unavailable "empty leftover live snapshot could not be removed" || return 1
            return 0
        fi
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would capture live ALSA mixer state with sudo alsactl -f $live_file store (best effort)"
        return 0
    fi
    if ! backup_prepare_store 2> /dev/null; then
        log_warn "Could not capture live mixer state to $live_file (backup dir unavailable); uninstall will fall back to the persisted-file snapshot."
        alsa_write_live_capture_unavailable "backup dir unavailable for live capture" || return 1
        return 0
    fi
    if sudo alsactl -f "$live_file" store 2> /dev/null && [ -s "$live_file" ]; then
        # Strong stale-sentinel variant: a stale sentinel whose
        # removal failed must not coexist with a fresh capture —
        # discard the just-stored snapshot (fail-safe: persisted
        # fallback for this cycle) rather than letting uninstall
        # ignore a legit live snapshot until manual removal.
        if [ "$sentinel_clear_failed" = "1" ] || [ -e "$sentinel_file" ] || [ -L "$sentinel_file" ]; then
            sudo rm -f "$live_file" 2> /dev/null || true
            log_warn "Captured live ALSA mixer state to $live_file but could not remove the stale live-capture-unavailable record $sentinel_file; discarding the just-captured live snapshot so the unavailable outcome stands for this cycle — remove $sentinel_file manually."
            return 0
        fi
        audio_sync_snapshot "$live_file" || return 1
        log_info "Captured live ALSA mixer state to $live_file"
        return 0
    fi
    # Failed or produced nothing: drop any partial file, then
    # record the unavailable outcome in the sentinel — it (plus
    # the cycle-evidence gate) is what stops a later reinstall
    # from promoting already-mutated controls. That block lasts
    # only for this cycle: uninstall ends it and a fresh install
    # recaptures cleanly.
    if [ -e "$live_file" ] || [ -L "$live_file" ]; then
        sudo rm -f "$live_file" 2> /dev/null || true
    fi
    log_warn "Could not capture live mixer state to $live_file (alsactl store failed or produced no state; no sound cards?); uninstall will fall back to the persisted-file snapshot; recording this live-capture outcome for the current install cycle — later reinstalls will not recapture already-mutated live controls."
    alsa_write_live_capture_unavailable "alsactl store failed or produced no state" || return 1
    return 0
}

snapshot_asound_state() {
    # Snapshot $ASOUND_STATE before anything mutates mixer state
    # (alsactl init, fix_mixers, alsactl store) in install_audio (#48).
    # backup_file_manifest_aware is first-wins (a reinstall keeps the
    # pre-install state) and records was_existing=false when the file
    # is absent, so rollback removes a state file alsactl created.
    # Raw amixer sets in fix_mixers need no per-control snapshot: their
    # persistent result IS asound.state, and uninstall reapplies the
    # pre-install state to the running cards with alsactl -I restore —
    # preferring the live snapshot captured just below (best-effort,
    # see snapshot_alsa_live_state).
    #
    # A9 hard stop: a tracked record with was_existing=true whose
    # recorded backup file has been deleted must abort BEFORE any
    # mutation (this snapshot is install's first step now) instead of
    # silently refreshing the baseline or keeping first-wins pointing
    # at a missing backup forever (uninstall deadlock). Manual
    # recovery is required; dry-run previews the abort as a warning.
    local recorded_state recorded_backup recorded_rc=0 live_pre_state="" live_pre_attr=""
    local pending
    pending="$(alsa_reapply_pending_path)"
    if [ -e "$pending" ] || [ -L "$pending" ]; then
        log_warn "An ALSA reapply is pending at $pending. Complete --uninstall before starting another install cycle."
        [ "${DRY_RUN:-0}" = "1" ] && return 0
        return 1
    fi
    recorded_state="$(manifest_record_was_existing "$ASOUND_STATE")"
    if [ "$recorded_state" = "corrupt" ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_warn "ALSA state record for $ASOUND_STATE is corrupt (corrupt manifest, or a matched record with missing/non-boolean was_existing); a real install would abort here. Fix or remove the corrupt manifest record manually, then retry."
            return 0
        fi
        log_error "ALSA state record for $ASOUND_STATE is corrupt (corrupt manifest, or a matched record with missing/non-boolean was_existing); refusing to snapshot. Fix or remove the corrupt manifest record manually, then retry."
        return 1
    fi
    if [ "$recorded_state" = "true" ]; then
        recorded_backup="$(manifest_recorded_backup_path "$ASOUND_STATE")" || recorded_rc=$?
        if [ "$recorded_rc" -eq 2 ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "Cannot verify the recorded ALSA state backup for $ASOUND_STATE (corrupt/unreadable manifest); a real install would abort here. Fix or remove the manifest manually, then retry."
                return 0
            fi
            log_error "Cannot verify the recorded ALSA state backup for $ASOUND_STATE (corrupt/unreadable manifest); refusing to snapshot. Fix or remove the manifest manually, then retry."
            return 1
        fi
    fi
    # Capture the asound pre-read BEFORE the aware writer creates or
    # refreshes this cycle's record: snapshot_alsa_live_state's
    # stale-leftover guard must judge whether a cycle was already in
    # progress before this install, not merely reflect the record
    # this very call is about to write.
    local baseline="$ASOUND_STATE" removed _shared
    read -r live_pre_state live_pre_attr removed _shared <<< "$(manifest_asound_pre_read "$ASOUND_STATE")"
    if [ "$removed" = false ]; then
        log_error "ALSA state has an incomplete removal record. Resolve it before installing."
        return 1
    fi
    local baseline_type="" expected=""
    if [ "$recorded_state" = true ]; then baseline="$recorded_backup"; fi
    if [ -z "$baseline" ]; then
        baseline_type=absent
    elif ! baseline_type="$(alsa_baseline_type "$baseline" "$recorded_state")"; then
        if [ "${DRY_RUN:-0}" = 1 ]; then
            log_warn "ALSA baseline is indeterminate without read access to $baseline."
            return 0
        fi
        log_error "Cannot verify ALSA baseline $baseline. Refusing to change mixer state."
        return 1
    fi
    if [ "$baseline_type" = absent ] && [ "$recorded_state" = true ]; then
        log_warn "ALSA state backup for $ASOUND_STATE was recorded (was_existing=true) but ${baseline:-<no backup recorded>} no longer exists. A real install would abort. Restore the backup or remove the stale manifest record manually, then retry."
        [ "${DRY_RUN:-0}" = 1 ] && return 0
        return 1
    fi
    if [ "$baseline_type" != regular ] && [ "$baseline_type" != absent ]; then
        log_error "Unsupported ALSA baseline $baseline. Expected a nonempty regular file."
        [ "${DRY_RUN:-0}" = 1 ] && return 0
        return 1
    fi
    if [ "$recorded_state" = absent ]; then expected="$baseline_type"; fi
    if ! backup_file_manifest_aware "$ASOUND_STATE" "audio" 0 "" "" "" "$expected"; then
        log_error "Failed to snapshot ALSA state $ASOUND_STATE; refusing to mutate mixer state without a rollback snapshot."
        return 1
    fi
    # Flush the snapshot tree and manifest, including newly created parents.
    if [ "${DRY_RUN:-0}" != 1 ] && ! sudo sync -f -- "$BACKUP_BASE_DIR" "$MANIFEST_FILE"; then
        log_error "Could not sync the persisted ALSA backup and manifest. Published recovery data may be incomplete. Verify the original against a trusted copy before retrying."
        return 1
    fi
    # Persisted snapshot succeeded (the authoritative abort-gate
    # above): missing controls are tolerated. A captured snapshot
    # must reach disk before changing controls.
    snapshot_alsa_live_state "$live_pre_state" "$live_pre_attr" || return 1
}

ssm4567_cget_switch_value() {
    # Read a boolean switch control on $1 ($2 = control name) via amixer cget.
    # Returns:
    #   0: stdout is strictly "off" or "on" (single ': values=' line)
    #   1: missing/multiple ': values=' lines or unexpected value
    #   2: invalid args, amixer unavailable, cget failed, or empty output
    local LC_ALL=C card_id="${1:-}" ctl_name="${2:-}" cget_out="" cget_rc=0
    local line="" rhs="" val="" count=0
    if [ -z "$card_id" ] || [ -z "$ctl_name" ] || ! avs_is_valid_card_id "$card_id"; then
        return 2
    fi
    command -v amixer > /dev/null 2>&1 || return 2
    cget_out="$(LC_ALL=C amixer -c"$card_id" cget name="$ctl_name" 2> /dev/null)" || cget_rc=$?
    if [ "$cget_rc" -ne 0 ] || [ -z "$cget_out" ]; then
        return 2
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*:[[:space:]]*values=(.*)$ ]]; then
            count=$((count + 1))
            rhs="${BASH_REMATCH[1]}"
            rhs="${rhs%"${rhs##*[![:space:]]}"}"
            val="$rhs"
        fi
    done <<< "$cget_out"
    if [ "$count" -ne 1 ]; then
        return 1
    fi
    case "$val" in
        off | on)
            printf '%s\n' "$val"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

ssm4567_mute_and_verify() {
    # Attempt to set all 4 SSM4567 Speaker/Boost switches off, then read back
    # each one via cget. Returns 0 ONLY when all 4 writes and all 4 readbacks
    # confirm "off".
    local LC_ALL=C card_id="${1:-}" ok=1 ctl="" val="" v_rc=0
    local -a ctls=(
        "Left Speaker Switch"
        "Right Speaker Switch"
        "Left Amplifier Boost Switch"
        "Right Amplifier Boost Switch"
    )
    if [ -z "$card_id" ] || ! avs_is_valid_card_id "$card_id"; then
        return 1
    fi
    command -v amixer > /dev/null 2>&1 || return 1
    for ctl in "${ctls[@]}"; do
        if ! LC_ALL=C amixer -c"$card_id" cset name="$ctl" off 2> /dev/null; then
            log_warn "  Failed to mute $ctl on $card_id"
            ok=0
        fi
    done
    for ctl in "${ctls[@]}"; do
        val=""
        v_rc=0
        val="$(ssm4567_cget_switch_value "$card_id" "$ctl")" || v_rc=$?
        if [ "$v_rc" -ne 0 ] || [ "$val" != "off" ]; then
            log_warn "  Could not confirm $ctl is off on $card_id (rc=$v_rc, value=${val:-unknown})"
            ok=0
        fi
    done
    [ "$ok" -eq 1 ]
}

FIX_MIXERS_SSM_PRESENT=0
FIX_MIXERS_SSM_SAFE=0
FIX_MIXERS_SSM_CARD=""

fix_mixers() {
    local ssm_init_failed="${1:-0}"
    local mixer_rc=0 ssm_rc=0 ssm_reason="" nau_rc=0 dmic_rc=0
    local left_ok=1 right_ok=1 live_left="" live_right="" live_left_rc=0 live_right_rc=0
    local pre_mute_ok=0 post_mute_ok=0 master_ok=0 dsp_ok=1
    local dsp_out="" dsp_rc=0 dsp_parse_rc=0 dsp_fb_out="" dsp_fb_rc=0 dsp_fb_parse_rc=0
    local has_amixer=0 ssm_card="" ssm_resolve_rc=0 ssm_label="SSM4567"
    local nau_card="" nau_resolve_rc=0 dmic_card="" dmic_resolve_rc=0
    local real_user="" ctl="" store_err=""
    local -a ssm_switch_ctls=(
        "Left Speaker Switch"
        "Right Speaker Switch"
        "Left Amplifier Boost Switch"
        "Right Amplifier Boost Switch"
    )
    FIX_MIXERS_SSM_PRESENT=0
    FIX_MIXERS_SSM_SAFE=0
    FIX_MIXERS_SSM_CARD=""

    log_info "Unmuting & setting ALSA mixers (using ALSA IDs) ..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        ssm_card="$(avs_resolve_card_id ssm4567)" || ssm_resolve_rc=$?
        case "$ssm_resolve_rc" in
            0)
                FIX_MIXERS_SSM_PRESENT=1
                FIX_MIXERS_SSM_SAFE=1
                FIX_MIXERS_SSM_CARD="$ssm_card"
                log_dryrun "amixer -c$ssm_card cset Speaker/Boost switches off (verify off), Master Left/Right 191 (verify <= 191), then DSP Volume / switches on, then sudo alsactl store $ssm_card"
                ;;
            1)
                FIX_MIXERS_SSM_SAFE=1
                log_dryrun "Card SSM4567 not present; would skip SSM4567 mixer setup"
                ;;
            2)
                log_dryrun "ALSA card table unreadable; real install would fail closed for SSM4567"
                ;;
            *)
                log_dryrun "Card SSM4567 identity ambiguous/inconsistent; real install would fail closed"
                ;;
        esac
        nau_card="$(avs_resolve_card_id nau8825)" || nau_resolve_rc=$?
        if [ "$nau_resolve_rc" -eq 0 ]; then
            log_dryrun "amixer -c$nau_card cset name='Headphone Volume' 63,63 && sudo alsactl store $nau_card"
        fi
        dmic_card="$(avs_resolve_card_id dmic)" || dmic_resolve_rc=$?
        if [ "$dmic_resolve_rc" -eq 0 ]; then
            log_dryrun "amixer -c$dmic_card cset name='DMIC Volume' 1500000000 && sudo alsactl store $dmic_card"
        fi
        return 0
    fi
    if command -v amixer > /dev/null 2>&1; then
        has_amixer=1
    fi

    # SSM4567 - speakers: resolve by exact driver name, defensively mute and
    # verify all 4 Speaker/Boost switches off FIRST, then set and read back
    # Left/Right Master Playback Volume <= 191 (0 dB) before touching DSP
    # Volume or enabling switches. Card-scoped `alsactl store` runs ONLY
    # when all SSM4567 steps succeed.
    # Note: DSP Volume range is 0..2147483647 (need large value, 120 would be mute).
    ssm_card="$(avs_resolve_card_id ssm4567)" || ssm_resolve_rc=$?
    case "$ssm_resolve_rc" in
        1)
            log_info "  Card SSM4567 not present"
            FIX_MIXERS_SSM_PRESENT=0
            FIX_MIXERS_SSM_SAFE=1
            ;;
        2)
            FIX_MIXERS_SSM_PRESENT=1
            FIX_MIXERS_SSM_SAFE=0
            ssm_rc=1
            log_warn "  Cannot read ALSA card table to identify SSM4567; skipping SSM4567 mixer changes and alsactl store"
            ;;
        3)
            FIX_MIXERS_SSM_PRESENT=1
            FIX_MIXERS_SSM_SAFE=0
            ssm_rc=1
            log_warn "  Card SSM4567 identity is ambiguous or inconsistent; skipping SSM4567 mixer changes and alsactl store"
            ;;
        0)
            FIX_MIXERS_SSM_PRESENT=1
            FIX_MIXERS_SSM_CARD="$ssm_card"
            ssm_label="$(avs_ssm4567_label "$ssm_card")"
            if [ "$has_amixer" != "1" ]; then
                ssm_rc=1
                log_warn "  amixer unavailable while $ssm_label is present; cannot mute or verify Master Playback Volume <= 191"
            elif ! LC_ALL=C amixer -c"$ssm_card" info > /dev/null 2>&1; then
                ssm_rc=1
                log_warn "  $ssm_label present in ALSA card table while 'amixer -c$ssm_card info' failed; cannot mute or verify Master Playback Volume <= 191"
            elif [ "$ssm_init_failed" = "1" ]; then
                ssm_rc=1
                if ssm4567_mute_and_verify "$ssm_card"; then
                    log_warn "  alsactl init failed for $ssm_label; all 4 Speaker/Boost switches confirmed off (DSP Volume, enable switches, and alsactl store skipped)"
                else
                    log_warn "  alsactl init failed for $ssm_label; attempted defensive mute, but could NOT verify all 4 Speaker/Boost switches are off — speaker output may still be enabled (DSP Volume, enable switches, and alsactl store skipped)"
                fi
            else
                if ssm4567_mute_and_verify "$ssm_card"; then
                    pre_mute_ok=1
                else
                    log_warn "  Could not confirm $ssm_label Speaker/Boost switches are off before adjusting Master; attempting to lower Master to 191 without enabling DSP or switches"
                fi
                LC_ALL=C amixer -c"$ssm_card" cset name='Left Master Playback Volume' 191 2> /dev/null || left_ok=0
                LC_ALL=C amixer -c"$ssm_card" cset name='Right Master Playback Volume' 191 2> /dev/null || right_ok=0
                live_left="$(ssm4567_master_live_value Left "$ssm_card")" || live_left_rc=$?
                live_right="$(ssm4567_master_live_value Right "$ssm_card")" || live_right_rc=$?
                if [ "$left_ok" != "1" ] || [ "$right_ok" != "1" ]; then
                    ssm_reason="failed to set Left/Right Master Playback Volume to 191 (left_ok=$left_ok, right_ok=$right_ok)"
                elif [ "$live_left_rc" -ne 0 ] || [ "$live_right_rc" -ne 0 ]; then
                    ssm_reason="failed to read back Left/Right Master Playback Volume (rc Left=$live_left_rc, Right=$live_right_rc)"
                elif ! ssm4567_is_canonical_uint "$live_left" || ! ssm4567_is_canonical_uint "$live_right"; then
                    ssm_reason="readback Left/Right Master Playback Volume is not a canonical integer"
                elif [ "${#live_left}" -gt 9 ] || [ "${#live_right}" -gt 9 ] || [ "$live_left" -gt 191 ] || [ "$live_right" -gt 191 ]; then
                    ssm_reason="readback Master Playback Volume exceeds 191 (Left=$live_left, Right=$live_right)"
                else
                    master_ok=1
                fi
                if [ "$pre_mute_ok" = "1" ] && [ "$master_ok" = "1" ]; then
                    real_user="$(get_real_user 2> /dev/null || true)"
                    if { [ -n "$real_user" ] && sudo -u "$real_user" env LC_ALL=C amixer -c"$ssm_card" cset name='DSP Volume' 1500000000 2> /dev/null; } \
                        || LC_ALL=C amixer -c"$ssm_card" cset name='DSP Volume' 1500000000 2> /dev/null \
                        || LC_ALL=C amixer -c"$ssm_card" sset 'DSP' 80% 2> /dev/null; then
                        dsp_rc=0
                        dsp_out="$(LC_ALL=C amixer -c"$ssm_card" cget name='DSP Volume' 2> /dev/null)" || dsp_rc=$?
                        if [ "$dsp_rc" -ne 0 ] || [ -z "$dsp_out" ]; then
                            log_warn "  Could not read back DSP Volume on $ssm_label (rc=$dsp_rc)"
                            dsp_ok=0
                        else
                            dsp_parse_rc=0
                            ssm4567_dsp_parse_values "$dsp_out" || dsp_parse_rc=$?
                            case "$dsp_parse_rc" in
                                0) ;;
                                1)
                                    if ! LC_ALL=C amixer -c"$ssm_card" cset name='DSP Volume' 2147483647 2> /dev/null; then
                                        log_warn "  Failed to raise muted DSP Volume on $ssm_label to 2147483647"
                                        dsp_ok=0
                                    else
                                        dsp_fb_rc=0
                                        dsp_fb_out="$(LC_ALL=C amixer -c"$ssm_card" cget name='DSP Volume' 2> /dev/null)" || dsp_fb_rc=$?
                                        if [ "$dsp_fb_rc" -ne 0 ] || [ -z "$dsp_fb_out" ]; then
                                            log_warn "  DSP Volume on $ssm_label unreadable after fallback to 2147483647 (rc=$dsp_fb_rc)"
                                            dsp_ok=0
                                        else
                                            dsp_fb_parse_rc=0
                                            ssm4567_dsp_parse_values "$dsp_fb_out" || dsp_fb_parse_rc=$?
                                            if [ "$dsp_fb_parse_rc" -ne 0 ]; then
                                                log_warn "  DSP Volume on $ssm_label still muted or malformed after fallback to 2147483647 (parse_rc=$dsp_fb_parse_rc)"
                                                dsp_ok=0
                                            fi
                                        fi
                                    fi
                                    ;;
                                *)
                                    log_warn "  DSP Volume readback on $ssm_label is malformed or missing values (parse_rc=$dsp_parse_rc)"
                                    dsp_ok=0
                                    ;;
                            esac
                        fi
                    else
                        log_warn "  Failed to set DSP Volume on $ssm_label"
                        dsp_ok=0
                    fi
                    if [ "$dsp_ok" = "1" ]; then
                        for ctl in "${ssm_switch_ctls[@]}"; do
                            if ! LC_ALL=C amixer -c"$ssm_card" cset name="$ctl" on 2> /dev/null; then
                                log_warn "  Failed to enable $ctl on $ssm_label"
                                ssm_rc=1
                            fi
                        done
                        if [ "$ssm_rc" = "0" ]; then
                            if ! store_err="$(sudo alsactl store "$ssm_card" 2>&1)"; then
                                store_err="${store_err%%$'\n'*}"
                                log_warn "  Failed to store ALSA state for $ssm_label: ${store_err:-unknown error}"
                                ssm_rc=1
                            else
                                # Only mark safe once persisted: a failed store leaves
                                # install incomplete (partial=1), so step 4 will not
                                # restart PipeWire/WirePlumber or pin on unpersisted state.
                                FIX_MIXERS_SSM_SAFE=1
                                if [ "$live_left" = "0" ] && [ "$live_right" = "0" ]; then
                                    log_info "  $ssm_label mixer configured (Master Playback Volume is 0 / muted)"
                                elif [ "$live_left" = "0" ] || [ "$live_right" = "0" ]; then
                                    log_info "  $ssm_label mixer configured (Master Playback Volume Left=$live_left, Right=$live_right)"
                                else
                                    log_success "  $ssm_label mixer unmuted"
                                fi
                            fi
                        elif ssm4567_mute_and_verify "$ssm_card"; then
                            log_warn "  Skipping 'alsactl store $ssm_card' because enabling Speaker/Boost switches failed on $ssm_label; all 4 Speaker/Boost switches confirmed back off"
                        else
                            log_warn "  Skipping 'alsactl store $ssm_card' because enabling Speaker/Boost switches failed on $ssm_label; attempted defensive mute, but could NOT verify all 4 Speaker/Boost switches are back off — speaker output may remain partially enabled"
                        fi
                    else
                        ssm_rc=1
                        log_warn "  $ssm_label DSP Volume failed; all 4 Speaker/Boost switches were left off (confirmed before Master adjustment) and alsactl store was skipped"
                    fi
                else
                    ssm_rc=1
                    if [ "$pre_mute_ok" != "1" ]; then
                        if [ "$master_ok" = "1" ]; then
                            ssm_reason="could not confirm Speaker/Boost switches were off before lowering Master (Master read back <= 191: Left=$live_left, Right=$live_right)"
                        else
                            ssm_reason="could not confirm Speaker/Boost switches were off before lowering Master, and $ssm_reason"
                        fi
                    fi
                    if [ "$master_ok" != "1" ]; then
                        if ssm4567_mute_and_verify "$ssm_card"; then
                            post_mute_ok=1
                        fi
                    fi
                    if [ "$post_mute_ok" = "1" ]; then
                        log_warn "  $ssm_label DSP Volume and Speaker/Boost switches not enabled (all 4 Speaker/Boost switches confirmed off): $ssm_reason"
                    else
                        log_warn "  $ssm_label DSP Volume and Speaker/Boost switches not enabled; attempted defensive mute, but could NOT verify all 4 Speaker/Boost switches are off — speaker output may still be enabled: $ssm_reason"
                    fi
                fi
            fi
            ;;
    esac

    # NAU8825 - headphones
    nau_card="$(avs_resolve_card_id nau8825)" || nau_resolve_rc=$?
    case "$nau_resolve_rc" in
        1) ;;
        2)
            log_warn "  Cannot read ALSA card table to identify NAU8825; skipping NAU8825 mixer setup and alsactl store"
            nau_rc=1
            ;;
        3)
            log_warn "  Card NAU8825 identity is ambiguous or inconsistent; skipping NAU8825 mixer setup and alsactl store"
            nau_rc=1
            ;;
        0)
            if [ "$has_amixer" != "1" ]; then
                log_warn "  amixer unavailable while NAU8825 ($nau_card) is present; skipping NAU8825 mixer setup"
                nau_rc=1
            elif ! LC_ALL=C amixer -c"$nau_card" info > /dev/null 2>&1; then
                log_warn "  NAU8825 ($nau_card) present while 'amixer -c$nau_card info' failed; skipping NAU8825 mixer setup"
                nau_rc=1
            else
                if ! { LC_ALL=C amixer -c"$nau_card" cset name='Headphone Volume' 63,63 2> /dev/null || LC_ALL=C amixer -c"$nau_card" sset 'Headphone' 100% 2> /dev/null; }; then
                    log_warn "  Failed to set Headphone Volume on $nau_card"
                    nau_rc=1
                fi
                if ! { LC_ALL=C amixer -c"$nau_card" cset name='Mic Volume' 255 2> /dev/null || LC_ALL=C amixer -c"$nau_card" sset 'Mic' 100% 2> /dev/null; }; then
                    log_warn "  Failed to set Mic Volume on $nau_card"
                    nau_rc=1
                fi
                if [ "$nau_rc" = "0" ]; then
                    if store_err="$(sudo alsactl store "$nau_card" 2>&1)"; then
                        log_success "  NAU8825 mixer set"
                    else
                        store_err="${store_err%%$'\n'*}"
                        log_warn "  Failed to store ALSA state for $nau_card: ${store_err:-unknown error}"
                        nau_rc=1
                    fi
                fi
            fi
            ;;
    esac

    # DMIC (range 0..2147483647, needs large value)
    dmic_card="$(avs_resolve_card_id dmic)" || dmic_resolve_rc=$?
    case "$dmic_resolve_rc" in
        1) ;;
        2)
            log_warn "  Cannot read ALSA card table to identify DMIC; skipping DMIC mixer setup and alsactl store"
            dmic_rc=1
            ;;
        3)
            log_warn "  Card DMIC identity is ambiguous or inconsistent; skipping DMIC mixer setup and alsactl store"
            dmic_rc=1
            ;;
        0)
            if [ "$has_amixer" != "1" ]; then
                log_warn "  amixer unavailable while DMIC ($dmic_card) is present; skipping DMIC mixer setup"
                dmic_rc=1
            elif ! LC_ALL=C amixer -c"$dmic_card" info > /dev/null 2>&1; then
                log_warn "  DMIC ($dmic_card) present while 'amixer -c$dmic_card info' failed; skipping DMIC mixer setup"
                dmic_rc=1
            else
                if ! { LC_ALL=C amixer -c"$dmic_card" cset name='DMIC Volume' 1500000000 2> /dev/null || LC_ALL=C amixer -c"$dmic_card" sset 'DMIC' 80% 2> /dev/null || LC_ALL=C amixer -c"$dmic_card" cset name='DMIC Volume' 2147483647 2> /dev/null; }; then
                    log_warn "  Failed to set DMIC Volume on $dmic_card"
                    dmic_rc=1
                fi
                if [ "$dmic_rc" = "0" ]; then
                    if store_err="$(sudo alsactl store "$dmic_card" 2>&1)"; then
                        log_success "  DMIC mixer set"
                    else
                        store_err="${store_err%%$'\n'*}"
                        log_warn "  Failed to store ALSA state for $dmic_card: ${store_err:-unknown error}"
                        dmic_rc=1
                    fi
                fi
            fi
            ;;
    esac

    if [ "$ssm_rc" != "0" ] || [ "$nau_rc" != "0" ] || [ "$dmic_rc" != "0" ]; then
        mixer_rc=1
    fi
    return "$mixer_rc"
}

# The original uid/gid/mode and xattrs live in a root-private timestamp
# directory. Only the digest crosses into the unprivileged removal process.
# Never use privileged reads on the live override or follow a final link.
legacy_override_digest() {
    local mode="$1" path="$2" user="${3:-}" home="${4:-}" expected="${5:-}"
    local -a runner=(sudo)
    if [ "${DRY_RUN:-0}" = 1 ]; then
        [ "$mode" = backup ] || return 1
        runner+=(-n)
    fi
    if [ "$mode" != backup ]; then runner+=(-u "$user"); fi
    local code="$_MANIFEST_PY_HELPERS"'
import hashlib, os, stat, sys
mode, path, base, home, expected = sys.argv[1:]
if mode == "backup":
    parent, name = os.path.split(path)
    base = os.path.realpath(base)
    if base == "/" or name in ("", ".", "..") or not os.path.realpath(parent).startswith(base + "/"):
        sys.exit("Unconfined override backup")
else:
    parent, name = os.path.split(path)
    fd = os.open(parent, os.O_DIRECTORY | os.O_PATH)
    pinned = os.readlink(f"/proc/self/fd/{fd}")
    if os.path.commonpath([home, pinned]) != home:
        sys.exit("Legacy parent escaped home")
    path = f"/proc/self/fd/{fd}/{name}"
try:
    if mode == "backup":
        verify_backup_snapshot(base, path)
    st = os.lstat(path)
except FileNotFoundError:
    sys.exit(4)
except OSError as exc:
    sys.exit(f"Cannot verify override: {exc}")
attrs = sorted((key, os.getxattr(path, key, follow_symlinks=False))
               for key in os.listxattr(path, follow_symlinks=False)
               if key.startswith(("user.", "security.", "system.posix_acl_")))
digest = hashlib.sha256(repr((st.st_mode, st.st_uid, st.st_gid, attrs)).encode())
if stat.S_ISREG(st.st_mode):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        if not os.path.samestat(st, os.fstat(stream.fileno())):
            sys.exit("Override replaced while opening")
        for block in iter(lambda: stream.read(65536), b""):
            digest.update(block)
elif stat.S_ISLNK(st.st_mode):
    digest.update(os.fsencode(os.readlink(path)))
else:
    sys.exit("Unsupported override type")
if mode != "remove":
    print(digest.hexdigest())
'
    # Only an unprivileged invocation receives the unlink operation.
    if [ "$mode" = remove ]; then
        code+='
current = os.stat(name, dir_fd=fd, follow_symlinks=False)
if digest.hexdigest() != expected or not os.path.samestat(st, current) or st.st_ctime_ns != current.st_ctime_ns:
    sys.exit(3)
os.unlink(name, dir_fd=fd)
'
    fi
    "${runner[@]}" python3 -I -c "$code" "$mode" "$path" "$BACKUP_BASE_DIR" "$home" "$expected"
}

deploy_wireplumber() {
    log_info "Deploying WirePlumber configs ..."
    # Per-file failures (missing source, backup/shared registration,
    # install, legacy backup/verify/remove) accumulate into rc;
    # remaining files are still attempted, and install_audio aborts
    # honestly on rc != 0 instead of logging a false "complete"
    # (A8/C1; shared-registration failure counts as deploy failure).
    local rc=0
    for src in "$WP_SRC_AVS" "$WP_SRC_DISABLE"; do
        if [ ! -f "$src" ]; then
            log_warn "  Source missing: $src"
            rc=1
            continue
        fi
        local dst
        if [ "$src" = "$WP_SRC_DISABLE" ]; then
            if [ "$WP_DST" != "${_WP_DST_AT_SOURCE:-}" ]; then
                dst="$WP_DST/50-disable-suspend.conf"
            else
                dst="$CHELL_SHARED_WP_SUSPEND_TARGET"
            fi
        else
            dst="$WP_DST/$(basename "$src")"
        fi
        if ! backup_file_manifest_aware "$dst" "audio"; then
            log_error "  Failed to back up $dst; not deploying it"
            rc=1
            continue
        fi
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "install -D -m 0644 $src -> $dst"
        elif sudo install -D -m 0644 "$src" "$dst"; then
            log_success "  Installed: $dst"
        else
            log_error "  Failed to install: $dst"
            rc=1
        fi
    done
    if [ "$rc" -ne 0 ]; then
        log_error "WirePlumber deployment failed; leaving legacy per-user configs in place."
        return "$rc"
    fi
    # Clean up legacy per-user WirePlumber override that shadows /etc
    # (review finding). Scope (A6): only the invoking (real) user's
    # config dir is cleaned and recorded; other users' homes are
    # intentionally untouched (their overrides, if any, are theirs to
    # remove). The config dir resolves the real user's
    # XDG_CONFIG_HOME (queried from that user's manager environment
    # via systemctl --user show-environment; strictly validated)
    # and uses ~/.config only when the query confirms it is unset.
    # Each legacy file is backed up
    # first via backup_file_manifest_aware (%N-precision timestamp
    # under $BACKUP_BASE_DIR, so same-second installs cannot
    # overwrite) with a user-scoped manifest record (user=$real_user,
    # backup_path = that timestamped copy); uninstall then restores
    # it with the owner's uid/gid instead of losing the user's
    # settings (#48). If the backup or the manifest record fails, the
    # legacy file is left in place.
    local real_user home_dir xdg_config_home try_uid home_real xdg_real
    real_user="$(get_real_user)"
    if [ -z "$real_user" ] || [ "$real_user" = "root" ]; then
        log_warn "  Skipping legacy per-user WirePlumber cleanup: no non-root real user (real_user='${real_user:-<empty>}')."
        return "$rc"
    fi
    log_info "Migrating only $real_user's WirePlumber overrides; other users are untouched."
    home_dir="$(getent passwd "$real_user" | cut -d: -f6)"
    if [[ "$home_dir" != /* || "$home_dir" = / ]]; then
        log_warn "Could not determine the home directory for $real_user. Leaving per-user overrides untouched."
        return 1
    fi
    xdg_config_home="$home_dir/.config"
    try_uid="$(id -u "$real_user" 2> /dev/null || true)"
    case "$try_uid" in
        '' | *[!0-9]*) try_uid="" ;;
    esac
    # Only a successful query without an XDG_CONFIG_HOME line permits
    # the default location. Query the user
    # manager's own environment (`systemctl --user
    # show-environment`, canonical for the session): a `printenv`
    # under `sudo -u` would only reflect sudo's PAM session, whose
    # environment is not imported from the user's logind session, so
    # it could miss an XDG_CONFIG_HOME the user manager carries.
    # show-environment prints one NAME=value line per variable, so
    # take the first exact `XDG_CONFIG_HOME=` prefix match.
    local queried_env="" xdg_env_line=""
    local xdg_warning="Could not determine $real_user's XDG_CONFIG_HOME. Leaving per-user overrides untouched. Verify the session and retry --install."
    if [ -n "$try_uid" ] && [ -d "$CROS_RUNTIME_DIR_BASE/$try_uid" ]; then
        local -a session_cmd=()
        if [ "$real_user" != "$(id -un)" ]; then session_cmd=(sudo -n -u "$real_user"); fi
        if ! queried_env="$("${session_cmd[@]}" env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$try_uid" systemctl --user show-environment 2> /dev/null)"; then
            log_warn "$xdg_warning"
            return 1
        fi
        while IFS= read -r xdg_env_line; do
            case "$xdg_env_line" in
                XDG_CONFIG_HOME=*)
                    xdg_config_home="${xdg_env_line#XDG_CONFIG_HOME=}"
                    break
                    ;;
            esac
        done <<< "$queried_env"
    elif [ -n "$try_uid" ] && path_absent "$CROS_RUNTIME_DIR_BASE/$try_uid"; then
        log_warn "  No runtime session for $real_user. Deferring per-user WirePlumber migration. Re-run --install after login."
        return "$rc"
    else
        log_warn "$xdg_warning"
        return 1
    fi
    if [[ "$xdg_config_home" != /* || "/$xdg_config_home/" == */../* ]] \
        || ! home_real="$(realpath -m -- "$home_dir")" \
        || ! xdg_real="$(realpath -m -- "$xdg_config_home")" \
        || [[ "$home_real" = / || ("$xdg_real" != "$home_real" && "$xdg_real" != "$home_real/"*) ]]; then
        log_warn "$xdg_warning"
        return 1
    fi
    local legacy legacy_force recorded_backup recorded_rc=0 post_backup post_rc=0
    local tracked_rc=0 removed_readback="" removed_readback_rc=0
    local backup_digest live_digest digest_rc
    local legacy_parent_real legacy_home_real legacy_parent_ok=0
    for legacy in "$xdg_config_home/wireplumber/wireplumber.conf.d/50-avs-rules.conf" \
        "$xdg_config_home/wireplumber/wireplumber.conf.d/50-avs-chell.conf"; do
        # -e misses dangling symlinks; -L catches them so they are
        # recorded + removed like regular files (A10). A dangling
        # link whose TARGET is outside the home still records: the
        # manifest writer scope-checks the link's parent-resolved
        # location, not its target (lib/backup.sh), and rollback
        # restores the link itself — whether the target is absent
        # at rollback OR present as an outside-pointing symlink
        # (the final component is never resolved; the link is
        # replaced as a link, never followed). (A parent component
        # resolving outside the home is still rejected and leaves
        # the file in place.)
        if [ ! -e "$legacy" ] && [ ! -L "$legacy" ]; then
            if [ "$(manifest_record_was_existing "$legacy")" = true ]; then
                recorded_backup="$(manifest_recorded_backup_path "$legacy")" || recorded_backup=""
                if [ "${DRY_RUN:-0}" = 1 ]; then
                    if [ -n "$recorded_backup" ] && sudo -n true 2> /dev/null && legacy_override_digest backup "$recorded_backup" > /dev/null 2>&1; then
                        log_dryrun "Verified legacy override backup for $legacy"
                    else
                        log_dryrun "Legacy override recovery is indeterminate until the saved backup for $legacy is verified."
                    fi
                elif [ -z "$recorded_backup" ] || ! legacy_override_digest backup "$recorded_backup" > /dev/null; then
                    log_warn "Missing or invalid backup for $legacy"
                    rc=1
                fi
            fi
            continue
        fi
        # Never rm -rf a real user directory that happens to sit at
        # the legacy path; warn and leave it (counts as a failure: it
        # keeps shadowing /etc). A symlink to a directory is NOT a
        # real directory: it falls through to the normal handling
        # below and is recorded + removed as a link (cp -a preserves
        # the link, rm removes the link itself, never its target).
        if [ -d "$legacy" ] && [ ! -L "$legacy" ]; then
            log_warn "  Legacy WirePlumber path $legacy is a directory; leaving it in place (remove it manually if it shadows /etc)"
            rc=1
            continue
        fi
        if [ ! -f "$legacy" ] && [ ! -L "$legacy" ]; then
            log_warn "  Refusing special file $legacy"
            rc=1
            continue
        fi
        log_warn "  Found legacy per-user WirePlumber config shadowing /etc: $legacy"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Would backup & remove $legacy (shadowing /etc)"
            continue
        fi
        # Transaction flag (#48 finding 3 / R3-2): when the target is
        # already tracked, commit removed=false BEFORE the drift
        # reads below and fail closed if that journal write fails —
        # no backup, no rm, file left, entry rc=1 (prior baseline and
        # flag byte-preserved on failure). This closes the window
        # where a prior removed=true survived while a recreated/
        # drifted file sat present (crash during the old warn+ignore
        # pre-mark). Untracked targets skip the pre-mark: the aware
        # call below creates the record with removed=false atomically
        # in the same write as the baseline (backup_file_manifest_
        # aware $5 -> manifest_add_entry $8), and the read-back
        # verification after it pins that contract. Rollback also
        # preserves a present user override if the pre-mark fails
        # or is interrupted while the prior true flag still stands.
        tracked_rc=0
        manifest_has_target "$legacy" || tracked_rc=$?
        if [ "$tracked_rc" -gt 1 ]; then
            log_warn "  Cannot tell whether $legacy is tracked (manifest corrupt/unreadable); leaving it in place"
            rc=1
            continue
        fi
        if [ "$tracked_rc" -eq 0 ]; then
            if ! manifest_set_removed_flag "$legacy" "audio" false; then
                log_warn "  Could not mark $legacy removed=false before backup; aborting this entry without backing up or removing it (journal write failed; prior baseline retained)"
                rc=1
                continue
            fi
        fi
        # Reinstall guard: this loop only runs for files that exist
        # now. If a tracked override was recreated by the user with
        # NEW content/type/target/mode (or its recorded backup is
        # gone), a force-0 aware call would keep the stale first
        # backup and the rm below would delete the new content
        # unrestored. Refresh the baseline then; an identical
        # recreate (or an untracked first sighting, where force is
        # equivalent) keeps force=0/first-wins. Empty recorded
        # backup with rc=0 (untracked) also selects force=1; a
        # corrupt/unreadable manifest instead yields rc=2 and skips
        # this entry (legacy file left in place) rather than
        # reaching the aware call at all. backup_file uses cp -a, so
        # the recorded backup carries the original type/mode/link.
        recorded_rc=0
        recorded_backup="$(manifest_recorded_backup_path "$legacy")" || recorded_rc=$?
        if [ "$recorded_rc" -eq 2 ]; then
            # Corrupt/unreadable manifest (rc=2, warning on
            # stderr): untracked cannot be assumed, so skip this
            # entry and leave the legacy file in place (same failure
            # posture as a failed backup).
            log_warn "  Cannot tell whether $legacy is tracked (manifest corrupt/unreadable); leaving it in place"
            rc=1
            continue
        fi
        legacy_force=1
        if [ -n "$recorded_backup" ]; then
            digest_rc=0
            backup_digest="$(legacy_override_digest backup "$recorded_backup")" || digest_rc=$?
            if [ "$digest_rc" = 0 ]; then
                if ! live_digest="$(legacy_override_digest live "$legacy" "$real_user" "$(realpath -m -- "$home_dir")")"; then
                    log_warn "Cannot read $legacy for comparison. Check permissions."
                    rc=1
                    continue
                fi
                if [ "$live_digest" = "$backup_digest" ]; then legacy_force=0; fi
            elif [ "$digest_rc" != 4 ]; then
                log_warn "  Invalid legacy backup $recorded_backup"
                rc=1
                continue
            fi
        fi
        if ! backup_file_manifest_aware "$legacy" "audio" "$legacy_force" "$real_user" false; then
            log_warn "  Backup failed; leaving $legacy in place (possible symlinked ~/.config/home outside the recorded user's home; it will keep shadowing the new config)"
            rc=1
            continue
        fi
        # Fail-closed read-back verification (replaces the old
        # warn+ignore post-backup mark): require the attributable
        # record to read back exactly removed=false before any rm is
        # attempted. Anything else (absent/true/invalid/unreadable/
        # corrupt) aborts this entry rc=1 with the file left in
        # place. This pins the $5/$8 threading contract against a
        # writer that preserves-not-sets.
        removed_readback_rc=0
        removed_readback="$(manifest_recorded_removed_flag "$legacy" "audio")" || removed_readback_rc=$?
        if [ "$removed_readback_rc" -ne 0 ] || [ "$removed_readback" != "false" ]; then
            log_warn "  Backed up $legacy but could not verify removed=false in the install manifest (read-back '${removed_readback:-<empty>}' rc=$removed_readback_rc); leaving it in place (no removal attempted)"
            rc=1
            continue
        fi
        # Parent-scope recheck before any removal: the legacy parent
        # must still resolve under the real user's home (a parent
        # swapped for an outside symlink after the backup would
        # otherwise let the rm below delete through the escape —
        # realpath -m, so a missing parent component still resolves
        # lexically). Refusal leaves the file and flag=false in place.
        legacy_parent_real="$(realpath -m -- "$(dirname "$legacy")" 2> /dev/null || true)"
        legacy_home_real="$(realpath -m -- "$home_dir" 2> /dev/null || true)"
        legacy_parent_ok=0
        if [ -n "$legacy_parent_real" ] && [ -n "$legacy_home_real" ]; then
            case "$legacy_parent_real" in
                "$legacy_home_real" | "$legacy_home_real"/*) legacy_parent_ok=1 ;;
            esac
        fi
        if [ "$legacy_parent_ok" != "1" ]; then
            log_warn "  Legacy WirePlumber path $legacy parent ${legacy_parent_real:-<unresolvable>} is outside $real_user's home ${legacy_home_real:-<unresolvable>}; leaving it in place (removed flag stays false)"
            rc=1
            continue
        fi
        # Race guard (A10): between the comparison/backup above and the rm
        # below, the user (or another process) may rewrite the legacy
        # file; deleting it would lose those edits unrestored.
        # Re-verify against the backup recorded for THIS target
        # (manifest read, not BACKUP_LAST_PATH: on a first-wins aware
        # return BACKUP_LAST_PATH keeps a PREVIOUS target's value).
        # Any drift: leave the file, count the failure, move on.
        post_rc=0
        post_backup="$(manifest_recorded_backup_path "$legacy")" || post_rc=$?
        if [ "$post_rc" -ne 0 ] || [ -z "$post_backup" ] || ! backup_digest="$(legacy_override_digest backup "$post_backup")"; then
            log_warn "  Backed up $legacy but cannot verify it is unchanged (recorded backup unavailable); leaving it in place"
            rc=1
            continue
        fi
        if legacy_override_digest remove "$legacy" "$real_user" "$legacy_home_real" "$backup_digest"; then
            if [ -e "$legacy" ] || [ -L "$legacy" ]; then
                log_warn "  Removed $legacy but it is still present; treating as a removal failure (removed flag stays false)"
                rc=1
            elif ! manifest_set_removed_flag "$legacy" "audio" true; then
                log_warn "  Removed $legacy but could not mark it removed=true in the install manifest; counting as failure (uninstall will restore from the recorded backup if the file stays absent, or preserve a recreated file)"
                rc=1
            else
                log_success "  Removed legacy per-user config $legacy (backup recorded in install manifest)"
            fi
        elif [ "$?" = 3 ]; then
            log_warn "  $legacy changed during backup; leaving the new content in place (re-run --install to migrate it)"
            rc=1
        else
            log_warn "  Backed up but could not remove $legacy"
            rc=1
        fi
    done
    return "$rc"
}

install_audio() {
    local partial=0
    log_section "Installing AVS Audio for HP Chromebook 13 G1 (Chell)"

    # Mutation gate (#42): exact Chell only, unless --allow-unverified or
    # DRY_RUN. A missing syscheck helper fails closed.
    if [ "$(type -t syscheck_require_mutation_allowed 2> /dev/null)" != "function" ]; then
        log_error "syscheck_require_mutation_allowed helper missing (lib/syscheck.sh); refusing to mutate unverified system."
        return 1
    fi
    syscheck_require_mutation_allowed audio || return 1
    if [ "${1:-}" = --lock-store ]; then audio_lock_store || return 1; fi
    log_info "Preflight: AVS modules & firmware"
    check_avs_modules_local || log_warn "Some AVS modules not loaded - will attempt to continue"
    check_avs_firmware_local || log_warn "AVS firmware check failed - will attempt to continue"

    # Snapshot asound.state FIRST (A8/C1): backup-only preflight,
    # before ANY other mutation (the checks above are read-only), so a
    # snapshot failure aborts with nothing applied — no half-install
    # hiding behind a late abort after UCM/WirePlumber changes. The
    # alsactl init/fix_mixers/store step at step 3 below stays where
    # it is; its snapshot already exists by then.
    if ! snapshot_asound_state; then
        log_error "ALSA state snapshot failed; aborting install before any changes."
        return 1
    fi

    # Capture the CONFIGURED wpctl default policy BEFORE any
    # graph-affecting mutation (UCM/WP steps, mixer init, restart):
    # the *-marked sink in wpctl status is the EFFECTIVE selection,
    # which automatic priority selection may have picked on its own;
    # the persisted pre-install policy is the Settings >
    # Default Configured Devices Audio/Sink entry (or its observed
    # absence). Capturing after the step-4 restart would snapshot
    # whatever the mutations already produced. The sidecar is
    # written NOW (first-wins); the SSM4567 pin itself still happens
    # at step 4, after the restart, and only when this capture
    # succeeded (wpctl_pin_allowed) — an unavailable capture skips
    # the pin rather than pinning blind with nothing to restore from.
    local wpctl_pin_allowed=0 wpctl_cap_user="" wpctl_cap_out="" wpctl_cap_rc=0 wpctl_cap_state="" wpctl_cap_name=""
    # Reset this run's sidecar-created tracking: the capture below
    # may fail before snapshot_wpctl_default runs, and a stale
    # CREATED=1 from an earlier install_audio call in this process
    # must never make the step-4 discard helper remove a
    # pre-existing sidecar.
    WPCTL_SIDECAR_CREATED=0
    WPCTL_SIDECAR_PATH=""
    WPCTL_SIDECAR_DISCARDED=0
    WPCTL_SIDECAR_DISCARD_FAILED=0
    wpctl_cap_user="$(get_real_user 2> /dev/null || true)"
    [ -n "$wpctl_cap_user" ] || wpctl_cap_user="$(id -un 2> /dev/null || true)"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would capture the configured wpctl default (node name, or observed unset) for ${wpctl_cap_user:-the real user} and snapshot it before any changes; the SSM4567 pin at step 4 runs only if that capture succeeds"
    else
        wpctl_cap_out="$(capture_wpctl_configured "$wpctl_cap_user")" || wpctl_cap_rc=$?
        if [ "$wpctl_cap_rc" -ne 0 ]; then
            log_warn "Could not capture the previous configured wpctl default for ${wpctl_cap_user:-the real user} (no usable WirePlumber session or unparseable Settings); SSM4567 will NOT be pinned and uninstall will not restore a previous configured default for this run."
        else
            wpctl_cap_state="$(printf '%s\n' "$wpctl_cap_out" | sed -n '1p')"
            wpctl_cap_name="$(printf '%s\n' "$wpctl_cap_out" | sed -n '2p')"
            if snapshot_wpctl_default "$wpctl_cap_state" "$wpctl_cap_name" "$wpctl_cap_user"; then
                wpctl_pin_allowed=1
            else
                log_warn "Could not snapshot the previous configured wpctl default for ${wpctl_cap_user:-the real user}; SSM4567 will NOT be pinned and uninstall will not restore a previous configured default for this run."
            fi
        fi
    fi

    # Early-abort retention (steps 1-2): an abort below returns rc 1
    # AFTER changes may already be applied (UCM fixes, recorded
    # backups) and BEFORE the final pin-skipped banner. A
    # just-captured sidecar is deliberately KEPT on those paths: the
    # install is partially applied, the sidecar IS the captured
    # pre-install policy, and a --uninstall rollback of the partial
    # install should restore it. The "uninstall will not restore"
    # banner only prints on the completed-install path, which early
    # aborts never reach. (Steps 1-2 are the only post-capture
    # aborts; step 3's alsactl/mixer work is best-effort and does not
    # return failure here.)
    log_step 1 5 "Fixing UCM fallbacks & PCM indices..."
    if ! fix_ucm_fallbacks; then
        log_error "UCM fallback symlinks could not be created; aborting install."
        wpctl_log_sidecar_retained_for_rollback
        return 1
    fi
    if ! fix_ucm_pcm_index; then
        log_error "UCM PCM indices are not usable for this kernel; aborting install (run --check)."
        wpctl_log_sidecar_retained_for_rollback
        return 1
    fi
    if ! fix_ucm_ssm4567_bootsequence; then
        log_error "SSM4567 BootSequence Master Playback Volume is not usable (steps already applied: pre-step snapshots [asound.state/live mixer snapshot, wpctl sidecar], UCM fallback symlinks, PCM index fixes, recorded backups); run --uninstall to roll back (if the stock alsa-ucm-conf file was missing or malformed, reinstall alsa-ucm-conf after rolling back), then retry (or run --check)."
        wpctl_log_sidecar_retained_for_rollback
        return 1
    fi

    log_step 2 5 "Deploying WirePlumber configs..."
    if ! deploy_wireplumber; then
        log_error "WirePlumber deployment incomplete (steps already applied: UCM fixes, recorded backups); run --uninstall to roll back, then retry"
        wpctl_log_sidecar_retained_for_rollback
        return 1
    fi

    log_step 3 5 "Initializing ALSA controls..."
    # asound.state was snapshotted before any mutation (top of this
    # function), so uninstall can restore the pre-install mixer state.
    local ssm_init_failed=0 init_role="" init_card="" init_rc=0
    FIX_MIXERS_SSM_PRESENT=0
    FIX_MIXERS_SSM_SAFE=0
    FIX_MIXERS_SSM_CARD=""
    if [ "${DRY_RUN:-0}" = "1" ]; then
        for init_role in ssm4567 nau8825 dmic hdmi; do
            init_card=""
            init_rc=0
            init_card="$(avs_resolve_card_id "$init_role")" || init_rc=$?
            case "$init_rc" in
                0) log_dryrun "sudo alsactl init $init_card" ;;
                1) log_dryrun "Card for role $init_role not present (skipping alsactl init)" ;;
                2) log_dryrun "ALSA card table unreadable for role $init_role (real install would fail closed)" ;;
                *) log_dryrun "Card identity ambiguous/inconsistent for role $init_role (real install would fail closed)" ;;
            esac
        done
        fix_mixers 0 || true
    else
        for init_role in ssm4567 nau8825 dmic hdmi; do
            init_card=""
            init_rc=0
            init_card="$(avs_resolve_card_id "$init_role")" || init_rc=$?
            case "$init_rc" in
                0)
                    sudo alsactl init "$init_card" 2>&1 | sed -n '1,20p'
                    if [ "${PIPESTATUS[0]}" != 0 ]; then
                        log_warn "alsactl init failed for card $init_card ($init_role)."
                        partial=1
                        if [ "$init_role" = "ssm4567" ]; then
                            ssm_init_failed=1
                        fi
                    fi
                    ;;
                1)
                    log_info "Card for role $init_role not present; skipping alsactl init."
                    ;;
                2)
                    log_warn "Cannot read ALSA card table to identify role $init_role; skipping alsactl init."
                    partial=1
                    if [ "$init_role" = "ssm4567" ]; then
                        ssm_init_failed=1
                    fi
                    ;;
                *)
                    log_warn "Ambiguous or inconsistent ALSA card identity for role $init_role; skipping alsactl init."
                    partial=1
                    if [ "$init_role" = "ssm4567" ]; then
                        ssm_init_failed=1
                    fi
                    ;;
            esac
        done
        fix_mixers "$ssm_init_failed" || partial=1
    fi

    log_step 4 5 "Restarting PipeWire & WirePlumber..."
    local real_user real_uid ssm_sink wp_status wp_names sink_section restarted=0 restart_rc=0 pin_done=0 ssm_count=0
    real_user="$(get_real_user)"
    real_uid="$(get_real_user_uid)"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would pin SSM4567 sink if found (the configured-default capture is previewed at the top of install)"
        log_dryrun "Restart PipeWire & WirePlumber for user $real_user (UID: $real_uid)"
    elif [ "$ssm_init_failed" = "1" ] || [ "$FIX_MIXERS_SSM_SAFE" != "1" ]; then
        partial=1
        log_warn "Skipping PipeWire/WirePlumber restart and default-sink pin because SSM4567 ALSA initialization or mixer safety verification failed (Master Playback Volume <= 191 not confirmed)."
        wpctl_discard_just_created_sidecar "SSM4567 mixer safety unverified"
    else
        # ONE strict restart helper (shared with uninstall): explicit
        # users resolve their uid via id -u and require
        # /run/user/<uid> (no literal-1000 fallback, no SETENV-tag
        # sudo form); an empty user keeps the invoker-session restart.
        restart_pw_for_user "$real_user" || restart_rc=$?
        case "$restart_rc" in
            0)
                restarted=1
                ;;
            1)
                partial=1
                restarted=0
                log_warn "Could not restart PipeWire/WirePlumber for ${real_user:-the current session}; skipping default-sink pin (the audio session may stay down until next login)."
                wpctl_discard_just_created_sidecar "PipeWire/WirePlumber restart failed"
                ;;
            *)
                log_warn "No usable PipeWire session for user $real_user (uid unresolved or no /run/user/<uid>); skipping the restart and default-sink pin this run."
                ;;
        esac
        if [ "$restarted" = "1" ]; then
            # WirePlumber needs 2-5s to rebuild the graph; wait before first poll
            log_info "Waiting for PipeWire graph rebuild..."
            sleep 2
            # Poll the Sinks section only (a Device: entry must not satisfy
            # the check and skip the default-sink pin below).
            for _ in $(seq 1 15); do
                wp_names="$(wpctl_as_real_user 1 status -n)" || wp_names=""
                if wpctl_sinks_section "$wp_names" | grep -qi "ssm4567"; then
                    break
                fi
                sleep 1
            done
            wp_names="$(wpctl_as_real_user 1 status -n)" || wp_names=""
            # A description cannot establish the node name needed to verify a pin.
            sink_section="$(wpctl_sinks_section "$wp_names")"
            # Best-effort: lock default sink to SSM4567 HiFi to clear stale
            # stereo-fallback. Takes the first sink in the Sinks section.
            ssm_sink="$(printf '%s\n' "$sink_section" | grep -i "ssm4567" | head -n1 | sed -E 's/^[^0-9]*([0-9]+)\..*/\1/')"
            case "$ssm_sink" in '' | *[!0-9]*) ssm_sink="" ;; esac
            ssm_count="$(printf '%s\n' "$sink_section" | grep -ci "ssm4567" || true)"
            case "$ssm_count" in '' | *[!0-9]*) ssm_count=0 ;; esac
            if [ -n "$ssm_sink" ]; then
                # Warn only — the pin choice (first match) is unchanged.
                if [ "$wpctl_pin_allowed" = "1" ] && [ "$ssm_count" -gt 1 ]; then
                    log_warn "Multiple SSM4567 sinks found ($ssm_count); pinning first match ($ssm_sink)."
                fi
                # The configured-default capture/snapshot already ran
                # at the top of install_audio, before any mutation
                # (#48). Pin ONLY when that capture succeeded
                # (wpctl_pin_allowed): pinning blind would
                # irreversibly replace the previous configured
                # policy with nothing to restore from.
                local expected_sink pin_safe=1 pin_reason="" pin_left="" pin_right="" pin_left_rc=0 pin_right_rc=0
                expected_sink="$(wpctl_sink_entries "$wp_names" | awk -F '\t' -v id="$ssm_sink" '$1 == id {print $2}')"
                if [ "$FIX_MIXERS_SSM_PRESENT" = "1" ]; then
                    pin_left="$(ssm4567_master_live_value Left "$FIX_MIXERS_SSM_CARD")" || pin_left_rc=$?
                    pin_right="$(ssm4567_master_live_value Right "$FIX_MIXERS_SSM_CARD")" || pin_right_rc=$?
                    if [ "$pin_left_rc" -ne 0 ] || [ "$pin_right_rc" -ne 0 ]; then
                        pin_safe=0
                        pin_reason="rc Left=$pin_left_rc, Right=$pin_right_rc"
                    elif ! ssm4567_is_canonical_uint "$pin_left" || ! ssm4567_is_canonical_uint "$pin_right"; then
                        pin_safe=0
                        pin_reason="non-canonical integer"
                    elif [ "${#pin_left}" -gt 9 ] || [ "${#pin_right}" -gt 9 ] || [ "$pin_left" -gt 191 ] || [ "$pin_right" -gt 191 ]; then
                        pin_safe=0
                        pin_reason="Left=$pin_left, Right=$pin_right"
                    fi
                fi
                if [ "$pin_safe" != "1" ]; then
                    partial=1
                    log_warn "SSM4567 live Master Playback Volume is no longer verified <= 191 after PipeWire/WirePlumber restart ($pin_reason); refusing to pin default sink."
                    wpctl_discard_just_created_sidecar "post-restart Master safety check failed"
                elif [ "$wpctl_pin_allowed" != "1" ]; then
                    log_warn "Could not capture the previous configured default; SSM4567 will NOT be pinned."
                elif [ -z "$expected_sink" ]; then
                    log_warn "Cannot identify the SSM4567 node. Leaving the default unchanged."
                    wpctl_discard_just_created_sidecar "unknown sink name"
                elif wpctl_set_default "$ssm_sink"; then
                    if wpctl_wait_configured "$wpctl_cap_user" "configured"$'\n'"$expected_sink"; then
                        pin_done=1
                        log_info "Pinned default sink to SSM4567 ($ssm_sink)."
                    else
                        partial=1
                        log_warn "Cannot verify configured SSM4567 policy. Retaining the original snapshot."
                    fi
                else
                    log_warn "SSM4567 sink $ssm_sink found, but set-default failed; leaving default unchanged."
                    # The pin did not happen, so a sidecar written by
                    # THIS run must not linger as a restore trap
                    # (first-wins would keep it and a later uninstall
                    # would "restore" over a default we never
                    # replaced). A pre-existing sidecar stays.
                    partial=1
                    wpctl_discard_just_created_sidecar "pin failed"
                fi
            elif [ -z "$sink_section" ]; then
                # Discard first, so the banner reports the
                # post-discard truth (a failed/pre-existing sidecar
                # still restores at uninstall).
                wpctl_discard_just_created_sidecar "no sink captured at pin time"
                log_warn "$(wpctl_pin_skipped_banner_text empty "$real_user")"
            else
                log_info "SSM4567 sink not found, leaving default unchanged."
                wpctl_discard_just_created_sidecar "SSM4567 sink not found"
            fi
            log_success "PipeWire & WirePlumber restarted."
        elif [ "$restart_rc" != "1" ]; then
            log_info "No active user session; changes will take effect after next login/reboot."
            wpctl_discard_just_created_sidecar "restart refused or unavailable"
        fi
    fi

    log_step 5 5 "Verifying..."
    local playback_safe=1
    if [ "${DRY_RUN:-0}" != "1" ]; then
        local step5_card="" step5_resolve_rc=0 step5_label="SSM4567"
        local aplay_out="" aplay_line="" ssm_aplay_found=0 ssm_pcm_idx="0"
        step5_card="$(avs_resolve_card_id ssm4567)" || step5_resolve_rc=$?
        if [ "$step5_resolve_rc" -eq 0 ]; then
            step5_label="$(avs_ssm4567_label "$step5_card")"
            if command -v aplay > /dev/null 2>&1; then
                aplay_out="$(LC_ALL=C aplay -l 2> /dev/null || true)"
                if ssm_pcm_idx="$(
                    LC_ALL=C
                    while IFS= read -r aplay_line; do
                        if [[ "$aplay_line" =~ ^card[[:space:]]+[0-9]+:[[:space:]]*([^[:space:]]+)[[:space:]]*\[ ]]; then
                            if [ "${BASH_REMATCH[1]}" = "$step5_card" ]; then
                                if [[ "$aplay_line" =~ ,[[:space:]]*device[[:space:]]+([0-9]+): ]]; then
                                    printf '%s\n' "${BASH_REMATCH[1]}"
                                else
                                    printf '%s\n' "0"
                                fi
                                exit 0
                            fi
                        fi
                    done <<< "$aplay_out"
                    exit 1
                )"; then
                    ssm_aplay_found=1
                    log_success "ALSA card '$step5_card' present."
                else
                    ssm_pcm_idx=""
                fi
            fi
        fi
        # NOTE: when run via sudo, bare `wpctl status` sees root's (empty)
        # session; wpctl_as_real_user queries the real user's session.
        wp_status="$(wpctl_as_real_user 1 status)" || wp_status=""
        wp_names="$(wpctl_as_real_user 1 status -n)" || wp_names=""
        sink_section="$(wpctl_sinks_section "$wp_names")"
        if [ -z "$sink_section" ]; then
            sink_section="$(wpctl_sinks_section "$wp_status")"
        fi
        if printf '%s\n' "$sink_section" | grep -qi "ssm4567"; then
            log_success "PipeWire Speaker sink (SSM4567) verified!"
        else
            log_warn "Speaker sink not yet visible - check 'wpctl status' after re-login"
        fi
        # Show default sink (first '*' line of the Sinks section; friendly names, not alsa_output)
        local default_sink
        default_sink="$(wpctl_default_sink_line "$wp_status" | sed -E 's/^\*[[:space:]]*//')"
        if [ -n "$default_sink" ]; then
            log_info "Default sink: $default_sink"
        fi
        # Always perform live Master readback (even when partial != 0) so the
        # user sees actual speaker safety state.
        local live_left="" live_right="" live_left_rc=0 live_right_rc=0 playback_reason="" muted_sides=""
        case "$step5_resolve_rc" in
            0)
                if ! command -v amixer > /dev/null 2>&1; then
                    playback_safe=0
                    playback_reason="amixer unavailable while $step5_label is present"
                    partial=1
                else
                    live_left="$(ssm4567_master_live_value Left "$step5_card")" || live_left_rc=$?
                    live_right="$(ssm4567_master_live_value Right "$step5_card")" || live_right_rc=$?
                    if [ "$live_left_rc" -ne 0 ] || [ "$live_right_rc" -ne 0 ]; then
                        playback_safe=0
                        playback_reason="could not confirm live Left/Right Master Playback Volume on $step5_label (rc Left=$live_left_rc, Right=$live_right_rc)"
                        partial=1
                    elif ! ssm4567_is_canonical_uint "$live_left" || ! ssm4567_is_canonical_uint "$live_right"; then
                        playback_safe=0
                        playback_reason="live Left/Right Master Playback Volume on $step5_label is not a canonical integer"
                        partial=1
                    elif [ "${#live_left}" -gt 9 ] || [ "${#live_right}" -gt 9 ] || [ "$live_left" -gt 191 ] || [ "$live_right" -gt 191 ]; then
                        playback_safe=0
                        playback_reason="live Master Playback Volume on $step5_label exceeds 191 (Left=$live_left, Right=$live_right)"
                        partial=1
                    fi
                fi
                ;;
            1)
                playback_safe=0
                playback_reason="card SSM4567 is absent"
                ;;
            2)
                playback_safe=0
                playback_reason="cannot read ALSA card table to identify SSM4567"
                partial=1
                ;;
            *)
                playback_safe=0
                playback_reason="card SSM4567 identity is ambiguous or inconsistent"
                partial=1
                ;;
        esac
        if [ "$step5_resolve_rc" -eq 1 ]; then
            log_info "Playback test skipped: card SSM4567 is absent."
        elif [ "$playback_safe" = "1" ]; then
            if [ "$live_left" -eq 0 ] && [ "$live_right" -eq 0 ]; then
                muted_sides="Left/Right"
            elif [ "$live_left" -eq 0 ]; then
                muted_sides="Left"
            elif [ "$live_right" -eq 0 ]; then
                muted_sides="Right"
            fi
            if [ -n "$muted_sides" ]; then
                log_info "Note: $step5_label $muted_sides Master Playback Volume is 0 (muted)."
            fi
            if [ "$partial" = "0" ]; then
                if [ "$ssm_aplay_found" = "1" ]; then
                    log_info "Test: speaker-test -D plughw:${step5_card},${ssm_pcm_idx} -c2 -l1  (or pw-play /usr/share/sounds/alsa/Front_Left.wav)"
                else
                    log_info "No matching 'aplay -l' playback device found for $step5_label; verify playback device before running speaker-test (or try pw-play /usr/share/sounds/alsa/Front_Left.wav)"
                fi
            else
                log_warn "Playback test recommendation withheld: install is incomplete (live $step5_label Master Playback Volume verified Left=$live_left, Right=$live_right <= 191)."
            fi
        else
            log_warn "Playback test recommendation withheld: $playback_reason — verify SSM4567 Master Playback Volume is <= 191 before testing speakers."
        fi
    fi

    if [ "${DRY_RUN:-0}" != "1" ] && [ "$pin_done" != "1" ]; then
        log_warn "$(wpctl_pin_skipped_banner_text final "$real_user")"
    fi
    if [ "$partial" != 0 ]; then
        log_warn "Audio installation incomplete or speaker safety unverified. Check ALSA mixer settings and WirePlumber policy."
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ] || [ "$playback_safe" = "1" ]; then
        log_success "AVS audio configuration complete! 🔊"
    else
        log_info "AVS audio configuration finished without speaker verification (card SSM4567 absent)."
    fi
}

# Hold a private advisory lock in the trusted backup directory for the CLI
# process lifetime, including stale sidecar checks, replacement and cleanup.
audio_lock_store() {
    [ "${DRY_RUN:-0}" != 1 ] || return 0
    backup_prepare_store || return 1
    if [ ! -r "$BACKUP_BASE_DIR" ] || [ ! -x "$BACKUP_BASE_DIR" ]; then
        log_error "Cannot access audio backups at $BACKUP_BASE_DIR. Run as root or ask an administrator for read and search access to the backup directory and search access through its parents. Keep write access restricted to administrators."
        return 1
    fi
    # Only the lock holder runs elevated. Its stdin is a private pipe
    # closed automatically when the CLI exits. Never unlink the lock file:
    # a new inode would allow a second process to bypass a held lock.
    local reply
    coproc AUDIO_LOCK {
        exec sudo -n python3 -I -c '
import fcntl, os, stat, sys
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
st = os.fstat(fd)
if (not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid()
        or st.st_nlink != 1 or stat.S_IMODE(st.st_mode) != 0o600):
    sys.exit("Unsafe audio lock file: expected a private regular file")
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit("Another audio operation holds the recovery lock")
print("locked", flush=True)
sys.stdin.buffer.read(1)
' "$BACKUP_BASE_DIR/.audio.lock"
    }
    if ! IFS= read -r -t 10 reply <&"${AUDIO_LOCK[0]}" || [ "$reply" != locked ]; then
        log_error "Unable to lock $BACKUP_BASE_DIR for audio recovery. Check sudo access, .audio.lock permissions and concurrent audio operations."
        return 1
    fi
}

main() {
    # A sourced dispatcher must release the coprocess descriptors on return.
    (
        trap audio_unlock_store EXIT
        audio_dispatch "$@"
    )
}

audio_unlock_store() {
    local pid="${AUDIO_LOCK_PID:-}" input="${AUDIO_LOCK[1]:-}"
    if [ -n "$pid" ] && [ -n "$input" ]; then
        exec {input}>&-
        wait "$pid" || true
    fi
}

audio_dispatch() {
    local action="install"
    while [ $# -gt 0 ]; do
        case "$1" in
            --install | -i)
                action="install"
                shift
                ;;
            --check | -c)
                action="check"
                shift
                ;;
            --uninstall | -u)
                action="uninstall"
                shift
                ;;
            --dry-run | -n)
                export DRY_RUN=1
                shift
                ;;
            --allow-unverified)
                export CROS_ENABLEMENT_ALLOW_UNVERIFIED=1
                shift
                ;;
            --help | -h)
                show_help
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    case "$action" in
        install) install_audio --lock-store ;;
        check) check_audio_status ;;
        uninstall) audio_lock_store && uninstall_audio ;;
    esac
}

# Allow the hermetic tests to source the functions without running the CLI.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
