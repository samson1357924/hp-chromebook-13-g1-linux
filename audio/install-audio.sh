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
source "$ROOT_DIR/lib/syscheck.sh" || true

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

# Legacy templates ship hw:${CardId},1 (SSM4567/NAU8825 playback and NAU8825
# capture) and hw:${CardId},2 (DMIC capture). The right boundary keeps
# multi-digit indices (,10/,12/,20) from matching.
UCM_STALE_INDEX_RE='hw:\$\{CardId\},[12]([^0-9]|$)'
UCM_ZERO_INDEX_RE='hw:\$\{CardId\},0([^0-9]|$)'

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
        wpctl "$@" 2> /dev/null || true
        return 0
    fi
    if [ "$real_user" = "root" ]; then
        euid="$(id -u 2> /dev/null || true)"
        if [ "$euid" = "0" ] && [ -d "$CROS_RUNTIME_DIR_BASE/0" ]; then
            XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/0" wpctl "$@" 2> /dev/null || true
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
        XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$real_uid" wpctl "$@" 2> /dev/null || true
    else
        [ "$noninteractive" = "1" ] && sudo_args=(-n)
        sudo "${sudo_args[@]}" -u "$real_user" env XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$real_uid" wpctl "$@" 2> /dev/null || true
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
    # either one ends the section PERMANENTLY — a later second Sinks:
    # block is never re-entered (and a *-marked line under a bare
    # Video header can never masquerade as the default sink).
    printf '%s\n' "$1" | awk '
        function stripped(line) {
            sub(/^[[:space:]│├└┌─|]+/, "", line)
            return line
        }
        {
            h = stripped($0)
            if (done) { next }
            if (h ~ /^Sinks:/) {
                if (seen) { done = 1; next }
                seen = 1; print; next
            }
            if (!seen) { next }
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

wpctl_default_sink_id() {
    # $1 = wpctl status output; print the numeric id of the *-marked
    # (default) sink in the Sinks section, or nothing when there is none.
    # Numeric-validated: a star line whose id segment (digits right
    # after "*"+spaces, before the name/[vol:...] tail) is missing
    # prints NOTHING (the sed alone would pass the whole line
    # through, and a loose [^0-9]* could even lift digits out of
    # "[vol: 0.40]").
    local line id
    line="$(wpctl_default_sink_line "$1")"
    [ -n "$line" ] || return 0
    id="$(printf '%s\n' "$line" \
        | sed -E 's/^\*[[:space:]]*([0-9]+)\..*/\1/' || true)"
    case "$id" in
        '' | *[!0-9]*) ;;
        *) printf '%s\n' "$id" ;;
    esac
}

wpctl_default_sink_name() {
    # $1 = wpctl status output; print the name (node name for
    # `status -n`, friendly description otherwise) of the *-marked
    # sink in the Sinks section, or nothing. Node ids are assigned
    # per WirePlumber session, so the name is the durable identity
    # of the pre-install default (#48 fix-up); the id is only a
    # fallback for restore resolution. Name = trailing bracket
    # content removed from the default line, as before.
    local line
    line="$(wpctl_default_sink_line "$1")"
    [ -n "$line" ] || return 0
    # Numeric-validated like wpctl_default_sink_id: no id segment
    # (digits right after "*"+spaces) on the star line means no
    # usable name (the sed alone would pass the whole line, minus
    # any bracket — or a "[vol: 0.40]" fragment — through).
    [[ "$line" =~ ^\*[[:space:]]*[0-9]+\. ]] || return 0
    printf '%s\n' "$line" \
        | sed -E 's/^\*[[:space:]]*[0-9]+\.[[:space:]]*//; s/[[:space:]]*\[.*$//' || true
}

wpctl_sink_id_for_name() {
    # $1 = wpctl status output $2 = sink name (node name for
    # `status -n`, friendly description for plain `status`); print the
    # current numeric id of the exactly-named sink in the Sinks
    # section. Exact name match (parsed like wpctl_default_sink_name:
    # strip the tree prefix, optional *, leading "id." segment and
    # trailing " [vol...]")), never a substring match — a superstring
    # sink listed first (e.g. ...-analog-stereo-surround before
    # ...-analog-stereo) must not shadow the exact node.
    local line normalized bare candidate id
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        # Tree-strip only (as wpctl_default_sink_line does), then
        # REQUIRE the id anchored there: optional "*" + spaces,
        # digits, "." — a line whose digits live only in e.g.
        # "[vol: 0.40]" is skipped, never mined for an id, and the
        # name/id extraction below strips only that anchored prefix.
        normalized="$(printf '%s' "$line" | sed -E 's/^[[:space:]│├└┌─|]+//')"
        [[ "$normalized" =~ ^(\*[[:space:]]*)?[0-9]+\. ]] || continue
        bare="$(printf '%s' "$normalized" | sed -E 's/^\*[[:space:]]*//')"
        candidate="$(printf '%s' "$bare" | sed -E 's/^[0-9]+\.[[:space:]]*//; s/[[:space:]]*\[.*$//')"
        if [ "$candidate" = "$2" ]; then
            id="$(printf '%s' "$bare" | sed -E 's/^([0-9]+)\..*/\1/')"
            case "$id" in
                '' | *[!0-9]*) ;;
                *)
                    printf '%s\n' "$id"
                    return 0
                    ;;
            esac
        fi
    done <<< "$(wpctl_sinks_section "$1")"
    return 0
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
    # the assignment (`out="$(wpctl_status_for_user ...)" || true`)
    # so the refusal status cannot trip errexit.
    local user="$1"
    shift
    local uid me euid
    me="$(id -un 2> /dev/null || true)"
    if [ -z "$user" ]; then
        wpctl "$@" 2> /dev/null || true
        return 0
    fi
    uid="$(id -u "$user" 2> /dev/null || true)"
    case "$uid" in
        '' | *[!0-9]*) return 1 ;;
    esac
    if [ "$user" = "root" ]; then
        euid="$(id -u 2> /dev/null || true)"
        if [ "$euid" = "0" ] && [ -d "$CROS_RUNTIME_DIR_BASE/0" ]; then
            XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/0" wpctl "$@" 2> /dev/null || true
            return 0
        fi
        return 1
    fi
    [ -d "$CROS_RUNTIME_DIR_BASE/$uid" ] || return 1
    if [ "$user" = "$me" ]; then
        XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" wpctl "$@" 2> /dev/null || true
    else
        sudo -n -u "$user" env XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$uid" wpctl "$@" 2> /dev/null || true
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
    # Read-only advisory
    # pre-read (same posture as manifest_recorded_backup_path in
    # lib/backup.sh: never via sudo inside $(...)); the aware writer
    # remains the authoritative check before any mutation.
    python3 -c '
import json, re, sys, os
mp, t = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    print("absent")
    sys.exit(0)
try:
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
except Exception:
    print("corrupt")
    sys.exit(0)
for r in records:
    if isinstance(r, dict) and r.get("target") == t:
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
' "$MANIFEST_FILE" "$1" 2> /dev/null || true
}

manifest_has_audio_records() {
    # rc 0 = the manifest holds at least one audio-owned record;
    # rc 1 = none (including an absent manifest); rc 2 = corrupt.
    # Read-only companion to manifest_record_was_existing. Malformed
    # records[].user/components in ANY record is corrupt (rc 2),
    # mirroring manifest_has_target validation in lib/backup.sh.
    [ -f "$MANIFEST_FILE" ] || return 1
    python3 -c '
import json, re, sys
mp = sys.argv[1]
try:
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

# Set to 1 by snapshot_wpctl_default when THIS call wrote a new
# sidecar, with WPCTL_SIDECAR_PATH holding the ACTUAL sidecar path
# written (snapshot resolves an empty user via get_real_user/id -un,
# which step 4's $real_user may not reproduce). install_audio step 4
# uses both to remove that just-written sidecar again when the pin
# fails (compromise keeping the snapshot API stable for direct
# callers/tests: the sidecar is written atomically via temp+rename
# inside the snapshot, and a failed pin in step 4 removes it; a
# pre-existing first-wins sidecar is never removed on pin failure).
WPCTL_SIDECAR_CREATED=0
WPCTL_SIDECAR_PATH=""

snapshot_wpctl_default() {
    # $1=prior default sink id $2=prior sink node name (may be empty)
    # $3=owning user [$4=prior friendly description (may be empty)]
    # The prior WirePlumber default is session state, not a deployed
    # file, so it is kept in a sidecar next to the backups rather than
    # inventing a non-file manifest record (#48). Sidecar format:
    # line 1 = captured id, line 2 = captured node name, line 3 =
    # captured friendly description (ids are session-scoped, so
    # restore resolves line 2, then line 3, against the then-current
    # session and only falls back to line 1 for legacy name-less
    # sidecars). First snapshot wins: a reinstall must not overwrite
    # the pre-install default (which is exactly the state our first
    # pin replaced) with the pinned id — UNLESS the existing sidecar
    # is malformed, or stale (the manifest no longer holds any audio
    # records, i.e. a previous cycle was rolled back but this
    # sidecar's restore was deferred/failed): those are replaced.
    # An empty/non-numeric prior id is a CAPTURE FAILURE (rc 1,
    # distinct from "no Sinks section" at the call site): install
    # step 4 then skips the pin instead of pinning blind with no
    # snapshot to restore from. A write failure also refuses (rc 1);
    # the write is temp-file + rename in the backup dir. The temp is
    # chmod 0644 (not the mktemp-default 0600) before the rename: the
    # content (sink id/node name/friendly description) is non-secret,
    # and the documented non-root ./setup.sh flow must be able to READ
    # the sudo-created sidecar back as the invoking user — the
    # first-wins sed above and the restore reads below run unprivileged.
    # A root-only 0600 sidecar would read as empty there, look
    # "malformed", and get a valid snapshot replaced / a valid sidecar
    # DELETED on restore with the default never restored. 0644 also
    # matches the manifest readability design in lib/backup.sh (the
    # manifest stays readable by the invoking user; the sudo'd writers
    # remain the authoritative checks).
    local prior_id="$1" prior_name="${2:-}" user="${3:-}" prior_desc="${4:-}"
    WPCTL_SIDECAR_CREATED=0
    WPCTL_SIDECAR_PATH=""
    [ -n "$user" ] || user="$(get_real_user 2> /dev/null || true)"
    [ -n "$user" ] || user="$(id -un 2> /dev/null || true)"
    if ! [[ "$prior_id" =~ ^[0-9]+$ ]]; then
        log_warn "Could not capture prior default sink id ('${prior_id:-<empty>}' is empty/non-numeric); no wpctl default snapshot taken."
        return 1
    fi
    if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        log_warn "Cannot snapshot wpctl default for invalid user '$user'."
        return 1
    fi
    local sidecar existing_id tmpfile audio_rc=0
    sidecar="$(wpctl_default_sidecar "$user")"
    if [ -e "$sidecar" ]; then
        existing_id="$(sed -n '1p' "$sidecar" 2> /dev/null | tr -d '[:space:]' || true)"
        if ! [[ "$existing_id" =~ ^[0-9]+$ ]]; then
            log_warn "Existing wpctl default sidecar $sidecar is malformed; replacing it with the current snapshot."
        else
            manifest_has_audio_records || audio_rc=$?
            if [ "$audio_rc" -eq 1 ]; then
                log_warn "Existing wpctl default sidecar $sidecar is stale (manifest has no audio records); replacing it."
            else
                # rc 0 (live records) or rc 2 (corrupt: cannot prove
                # staleness) — first snapshot wins either way.
                log_info "Keeping first wpctl default snapshot: $sidecar"
                return 0
            fi
        fi
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would snapshot wpctl default sink $prior_id for $user to $sidecar"
        return 0
    fi
    if [[ "$prior_name" == *$'\n'* || "$prior_name" == *$'\r'* ]]; then
        prior_name=""
    fi
    if [[ "$prior_desc" == *$'\n'* || "$prior_desc" == *$'\r'* ]]; then
        prior_desc=""
    fi
    sudo mkdir -p "$BACKUP_BASE_DIR" || return 1
    tmpfile="$(sudo mktemp "$BACKUP_BASE_DIR/.wpctl-default-XXXXXX" 2> /dev/null || true)"
    [ -n "$tmpfile" ] || return 1
    if ! sudo chmod 0644 "$tmpfile" 2> /dev/null; then
        sudo rm -f "$tmpfile" 2> /dev/null || true
        return 1
    fi
    if ! {
        printf '%s\n' "$prior_id"
        printf '%s\n' "$prior_name"
        printf '%s\n' "$prior_desc"
    } | sudo tee "$tmpfile" > /dev/null; then
        sudo rm -f "$tmpfile" 2> /dev/null || true
        return 1
    fi
    if ! sudo mv "$tmpfile" "$sidecar"; then
        sudo rm -f "$tmpfile" 2> /dev/null || true
        return 1
    fi
    WPCTL_SIDECAR_CREATED=1
    WPCTL_SIDECAR_PATH="$sidecar"
}

restore_wpctl_default() {
    # Restore the wpctl default from each sidecar as its owning user.
    # Resolution (A1): exact node-name match against live `status -n`;
    # if that fails, exact friendly-description match (sidecar line 3,
    # captured at snapshot) against plain `status` — legacy two-line
    # sidecars skip the description step. Only when NO name was
    # captured may the stored (session-scoped) id be pinned, with an
    # unverified-id warning. A captured name/description that no
    # longer resolves FAILS the restore: the stored id is NOT reused
    # (it may now belong to a different sink), the sidecar is KEPT for
    # retry, and the function returns non-zero so uninstall reports
    # the deferral honestly. On success the sidecar is removed and
    # the rm is checked. Best-effort per sidecar, rc accumulates.
    local sidecar base user prior_id prior_name="" prior_desc="" live_status="" resolved_id="" rc=0
    for sidecar in "$BACKUP_BASE_DIR"/wpctl-default-*.txt; do
        [ -e "$sidecar" ] || continue
        base="$(basename "$sidecar")"
        user="${base#wpctl-default-}"
        user="${user%.txt}"
        prior_id="$(sed -n '1p' "$sidecar" 2> /dev/null | tr -d '[:space:]' || true)"
        prior_name="$(sed -n '2p' "$sidecar" 2> /dev/null || true)"
        prior_desc="$(sed -n '3p' "$sidecar" 2> /dev/null || true)"
        if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || ! [[ "$prior_id" =~ ^[0-9]+$ ]]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "Ignoring malformed wpctl default sidecar $sidecar; would remove it."
            else
                log_warn "Ignoring malformed wpctl default sidecar $sidecar; removing it."
                if ! sudo rm -f "$sidecar" 2> /dev/null; then
                    log_warn "Could not remove malformed wpctl default sidecar $sidecar; remove it manually."
                    rc=1
                fi
            fi
            continue
        fi
        # Read-only resolution (also in dry-run, so the preview is
        # accurate); the strict status helper returns 1 with empty
        # output when the owner's session is unreachable — guarded so
        # errexit cannot trip on the refusal.
        resolved_id=""
        if [ -n "$prior_name" ]; then
            live_status="$(wpctl_status_for_user "$user" status -n)" || live_status=""
            resolved_id="$(wpctl_sink_id_for_name "$live_status" "$prior_name")"
            if [ -z "$resolved_id" ] && [ -n "$prior_desc" ]; then
                live_status="$(wpctl_status_for_user "$user" status)" || live_status=""
                resolved_id="$(wpctl_sink_id_for_name "$live_status" "$prior_desc")"
            fi
        fi
        if [ "${DRY_RUN:-0}" = "1" ]; then
            if [ -n "$prior_name" ] && [ -z "$resolved_id" ]; then
                log_dryrun "Would fail to restore wpctl default sink '$prior_name' for $user (no longer present); sidecar would be kept for retry"
            elif [ -n "$prior_name" ]; then
                log_dryrun "Would restore wpctl default sink $resolved_id ('$prior_name') for $user"
            else
                log_dryrun "Would restore wpctl default sink $prior_id for $user (stored id, unverified)"
            fi
            continue
        fi
        if [ -n "$prior_name" ] && [ -z "$resolved_id" ]; then
            log_warn "Cannot restore wpctl default for $user: previous default '$prior_name' no longer present; leaving current default unchanged (stored id not reused); sidecar kept for retry (run --uninstall again after logging in)."
            rc=1
            continue
        fi
        if [ -z "$prior_name" ]; then
            resolved_id="$prior_id"
            log_warn "Restoring wpctl default for $user using stored id $prior_id (no node name captured; session-scoped id is unverified)."
        fi
        if wpctl_set_default_for_user "$user" "$resolved_id"; then
            log_success "Restored wpctl default sink $resolved_id for $user."
            if ! sudo rm -f "$sidecar" 2> /dev/null; then
                log_warn "Restored wpctl default for $user but could not remove sidecar $sidecar; remove it manually."
                rc=1
            fi
        else
            log_warn "Could not restore wpctl default sink $resolved_id for $user; sidecar kept for retry (run --uninstall again after logging in)."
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
    echo "  --help, -h         Show this help message"
    echo ""
    echo "Rollback / Uninstall (--uninstall):"
    echo "  Restores audio changes tracked in the manifest: system WirePlumber/UCM"
    echo "  configs (files co-owned with other components, e.g."
    echo "  50-disable-suspend.conf shared with power, are only released by this"
    echo "  uninstall and left in place), the invoking (real) user's removed legacy"
    echo "  WirePlumber overrides (~/.config/wireplumber/wireplumber.conf.d or the"
    echo "  \$XDG_CONFIG_HOME equivalent; \$XDG_CONFIG_HOME is honored only when"
    echo "  queryable from the real user's session and inside their home, else"
    echo "  ~/.config fallback with a warning; uninstall restores by the record's"
    echo "  owner), the pre-install ALSA mixer state file"
    echo "  (/var/lib/alsa/asound.state snapshot, or removal of the alsactl-created"
    echo "  file if none existed before install; live reload is best-effort and"
    echo "  may only apply at next boot/login), and the previous wpctl default sink"
    echo "  when it was captured and can still be resolved by name (legacy"
    echo "  name-less sidecars fall back to the stored id, unverified). Only the"
    echo "  invoking user's home is migrated at install; uninstall restores"
    echo "  tracked legacy records by their recorded owner (whoever runs it);"
    echo "  untracked files of other users are not touched."
    echo "  If the previous default sink could not be captured (no active PipeWire"
    echo "  session at install), the SSM4567 pin is skipped and uninstall will not"
    echo "  change the default sink on account of that run (an earlier captured"
    echo "  default may still be restored). If the previous sink no longer exists"
    echo "  at uninstall, the current default is left unchanged; re-run uninstall"
    echo "  after login if the wpctl restore was deferred (sidecar kept for retry)."
    echo "  Recorded backups live under the backup directory"
    echo "  (/var/backups/cros-enablement by default; override:"
    echo "  CROS_ENABLEMENT_BACKUP_DIR -- must match the value used at install, or"
    echo "  recorded paths are rejected); if backups were moved/deleted, the"
    echo "  affected records fail loudly and are kept for manual recovery --"
    echo "  uninstall does not silently succeed for them."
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

    log_info "ALSA Mixers (using ALSA IDs - card numbers are dynamic):"
    for id in SSM4567 NAU8825 DMIC HDMI; do
        if amixer -c"$id" info > /dev/null 2>&1; then
            log_info "  Card $id: $(amixer -c"$id" info 2> /dev/null | head -n1) - $(amixer -c"$id" scontrols 2> /dev/null | head -n 3 | tr '\n' ';')"
        fi
    done
    local dsp_volume
    dsp_volume="$(amixer -cSSM4567 cget name='DSP Volume' 2> /dev/null || true)"
    if ! amixer -cSSM4567 info > /dev/null 2>&1; then
        log_warn "  Card SSM4567 not present; cannot verify DSP Volume"
    elif [ -z "$dsp_volume" ]; then
        log_warn "  Cannot verify DSP Volume on SSM4567 (control missing)"
    elif printf '%s\n' "$dsp_volume" | grep -q "values=0"; then
        log_warn "  SSM4567 DSP Volume is 0 (muted)!"
    else
        log_success "  SSM4567 DSP Volume non-zero"
    fi

    log_info "WirePlumber Configs:"
    for f in "$WP_DST/50-avs-chell.conf" "$WP_DST/50-disable-suspend.conf"; do
        if [ -f "$f" ]; then log_success "  Found: $f"; else log_warn "  Missing: $f"; fi
    done

    if command -v wpctl > /dev/null 2>&1; then
        # Same root-session pitfall as install verification: prefer the real
        # user's session. Node names (wpctl status -n) are authoritative;
        # descriptions are only a fallback because the WirePlumber config
        # that adds "(SSM4567)" may not be loaded yet.
        local _wp_check _wp_names _sink_section
        _wp_check="$(wpctl_as_real_user 1 status)" || true
        _wp_names="$(wpctl_as_real_user 1 status -n)" || true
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
        for card in SSM4567 NAU8825 HDMI DMIC; do
            if alsaucm -c "hw:$card" dump text 2>&1 | grep -q "Verb.HiFi"; then
                log_success "  hw:$card Verb.HiFi OK"
            else
                log_warn "  hw:$card Verb.HiFi missing (UCM not loaded)"
            fi
        done
    fi
    return $miss
}

restart_pw_for_user() {
    # $1=user — restart PipeWire/WirePlumber in that user's session.
    # Returns 0 on success, 1 when the restart was attempted and
    # systemctl/sudo failed, and 2 when an explicit user was REFUSED
    # (uid does not resolve numerically via id -u, or /run/user/<uid>
    # does not exist; root additionally requires euid 0 and
    # /run/user/0) — a refusal attempts NOTHING and never falls back
    # into the invoker's session (strict, like wpctl_status_for_user).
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
        if [ "$euid" = "0" ] && [ -d "$CROS_RUNTIME_DIR_BASE/0" ]; then
            rc=0
            XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/0" systemctl --user restart pipewire wireplumber 2> /dev/null || rc=$?
            [ "$rc" -eq 0 ] && return 0
            return 1
        fi
        return 2
    fi
    [ -d "$CROS_RUNTIME_DIR_BASE/$uid" ] || return 2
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

restart_pw_for_real_user() {
    # Restart PipeWire/WirePlumber for the real user's session via
    # restart_pw_for_user (the ONE helper install step 4 also uses).
    # Warns honestly on failure/refusal but always returns 0: the
    # wpctl/ALSA steps that follow are best-effort and report their
    # own deferred state (a down session fails the wpctl restore,
    # which keeps its sidecar and fails the uninstall rc).
    local real_user rc=0
    real_user="$(get_real_user)"
    restart_pw_for_user "$real_user" || rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ -n "$real_user" ]; then
            log_warn "Could not restart PipeWire/WirePlumber for $real_user; the audio session may stay down until next login."
        else
            log_warn "Could not restart PipeWire/WirePlumber for the current session; the audio session may stay down until next login."
        fi
    fi
    return 0
}

uninstall_audio() {
    log_section "Uninstalling Chell AVS Audio Configs"
    local rc=0 restore_rc=0 pre_asound="absent"
    # Pre-read (before rollback) whether THIS run will roll back an
    # asound.state record — the ALSA reapply below must run only in
    # that case: was_existing=false means rollback removes the file
    # alsactl created (nothing to reapply), and no record means a
    # bare re-run/legacy manifest must not clobber live mixer tweaks
    # with an unconditional alsactl restore (A11). The token is
    # carried in $pre_asound: "corrupt" (manifest_record_was_existing
    # fail-closed on an unparsable/malformed manifest) also skips the
    # reapply, but is worded as unreadable below, distinct from
    # "absent" (no record rolled back).
    if [ -f "$MANIFEST_FILE" ]; then
        pre_asound="$(manifest_record_was_existing "$ASOUND_STATE")"
    fi
    if [ ! -f "$MANIFEST_FILE" ]; then
        # The wpctl sidecar can outlive a manually deleted manifest, so
        # still attempt its restore before the no-op return — restarting
        # the session first (best effort) so wpctl can reach it, same
        # order as the manifest path. With no sidecar there is nothing
        # to do at all (and no restart): a clean system is an
        # idempotent no-op and `setup.sh --uninstall --dry-run` passes.
        local sidecar found_sidecar=0
        for sidecar in "$BACKUP_BASE_DIR"/wpctl-default-*.txt; do
            if [ -e "$sidecar" ]; then
                found_sidecar=1
                break
            fi
        done
        if [ "$found_sidecar" = "1" ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would restart PipeWire/WirePlumber for the real user session"
            else
                restart_pw_for_real_user
            fi
            restore_wpctl_default || restore_rc=1
        fi
        log_warn "No install manifest found at $MANIFEST_FILE; nothing to roll back."
        return "$restore_rc"
    fi
    rollback_component "audio" || rc=1
    if [ "$rc" -ne 0 ]; then
        log_error "Audio rollback failed; ALSA/WirePlumber restore deferred until rollback succeeds; re-run --uninstall."
        return "$rc"
    fi
    # Restart PipeWire/WirePlumber FIRST (A5): a restart after the
    # alsactl/wpctl restores below would renumber nodes and could
    # reapply WirePlumber's own default over the restored one;
    # restarting first also brings a down session up so the wpctl
    # restore can reach it (instead of destroying its sidecar).
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would restart PipeWire/WirePlumber for the real user session"
    else
        restart_pw_for_real_user
    fi
    # ALSA: reapply the restored asound.state to the running cards
    # only when this run rolled back a record that existed before
    # install (pre-read above). Best-effort with a warning, as before.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        case "$pre_asound" in
            true) log_dryrun "Would run alsactl restore to reapply restored $ASOUND_STATE" ;;
            false) log_dryrun "Would skip alsactl restore ($ASOUND_STATE did not exist before install and was removed by rollback)" ;;
            corrupt) log_dryrun "Would skip alsactl restore (asound.state record status unreadable (corrupt manifest?))" ;;
            *) log_dryrun "Would skip alsactl restore (no asound.state record rolled back)" ;;
        esac
    else
        case "$pre_asound" in
            true)
                sudo alsactl restore 2> /dev/null || log_warn "alsactl restore failed (best effort); restored ALSA state $ASOUND_STATE will apply on next boot/login."
                ;;
            false)
                log_info "asound.state did not exist before install and was removed; live mixer state is unchanged until reboot."
                ;;
            corrupt)
                log_info "asound.state record status unreadable (corrupt manifest?); skipping alsactl restore."
                ;;
            *)
                log_info "No asound.state record rolled back; skipping alsactl restore."
                ;;
        esac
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
    if [ "$restore_rc" -ne 0 ]; then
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

snapshot_asound_state() {
    # Snapshot $ASOUND_STATE before anything mutates mixer state
    # (alsactl init, fix_mixers, alsactl store) in install_audio (#48).
    # backup_file_manifest_aware is first-wins (a reinstall keeps the
    # pre-install state) and records was_existing=false when the file
    # is absent, so rollback removes a state file alsactl created.
    # Raw amixer sets in fix_mixers need no per-control snapshot: their
    # persistent result IS asound.state, and uninstall reapplies the
    # restored file to the running cards with alsactl restore.
    #
    # A9 hard stop: a tracked record with was_existing=true whose
    # recorded backup file has been deleted must abort BEFORE any
    # mutation (this snapshot is install's first step now) instead of
    # silently refreshing the baseline or keeping first-wins pointing
    # at a missing backup forever (uninstall deadlock). Manual
    # recovery is required; dry-run previews the abort as a warning.
    local recorded_state recorded_backup recorded_rc=0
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
        if [ -z "$recorded_backup" ] || { [ ! -e "$recorded_backup" ] && [ ! -L "$recorded_backup" ]; }; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "ALSA state backup for $ASOUND_STATE was recorded (was_existing=true) but ${recorded_backup:-<no backup recorded>} no longer exists; a real install would abort here. Restore the backup or remove the stale manifest record manually, then retry."
                return 0
            fi
            log_error "ALSA state backup for $ASOUND_STATE was recorded (was_existing=true) but its backup file ${recorded_backup:-<none recorded>} no longer exists; refusing to refresh the baseline. Restore the backup file manually (or remove the stale manifest record for $ASOUND_STATE), then re-run --install."
            return 1
        fi
    fi
    if ! backup_file_manifest_aware "$ASOUND_STATE" "audio"; then
        log_error "Failed to snapshot ALSA state $ASOUND_STATE; refusing to mutate mixer state without a rollback snapshot."
        return 1
    fi
}

fix_mixers() {
    log_info "Unmuting & setting ALSA mixers (using ALSA IDs) ..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "amixer -cSSM4567 cset name='DSP Volume' 1500000000 / name='Left Master Playback Volume' 191"
        log_dryrun "amixer -cNAU8825 cset name='Headphone Volume' 63,63"
        return 0
    fi
    # SSM4567 - speakers (use name= syntax; sset fallback for locale)
    # Note: DSP Volume range is 0..2147483647 (need large value, 120 would be mute)
    if amixer -cSSM4567 info > /dev/null 2>&1; then
        sudo -u "$(get_real_user)" amixer -cSSM4567 cset name='DSP Volume' 1500000000 2> /dev/null || amixer -cSSM4567 cset name='DSP Volume' 1500000000 2> /dev/null || amixer -cSSM4567 sset 'DSP' 80% 2> /dev/null || true
        if amixer -cSSM4567 cget name='DSP Volume' 2> /dev/null | grep -q "values=0"; then
            amixer -cSSM4567 cset name='DSP Volume' 2147483647 2> /dev/null || true
        fi
        amixer -cSSM4567 cset name='Left Master Playback Volume' 191 2> /dev/null || amixer -cSSM4567 sset 'Left Master' 80% 2> /dev/null || true
        amixer -cSSM4567 cset name='Right Master Playback Volume' 191 2> /dev/null || amixer -cSSM4567 sset 'Right Master' 80% 2> /dev/null || true
        amixer -cSSM4567 cset name='Left Speaker Switch' on 2> /dev/null || true
        amixer -cSSM4567 cset name='Right Speaker Switch' on 2> /dev/null || true
        amixer -cSSM4567 cset name='Left Amplifier Boost Switch' on 2> /dev/null || true
        amixer -cSSM4567 cset name='Right Amplifier Boost Switch' on 2> /dev/null || true
        log_success "  SSM4567 mixer unmuted"
    fi
    # NAU8825 - headphones
    if amixer -cNAU8825 info > /dev/null 2>&1; then
        amixer -cNAU8825 cset name='Headphone Volume' 63,63 2> /dev/null || amixer -cNAU8825 sset 'Headphone' 100% 2> /dev/null || true
        amixer -cNAU8825 cset name='Mic Volume' 255 2> /dev/null || amixer -cNAU8825 sset 'Mic' 100% 2> /dev/null || true
        log_success "  NAU8825 mixer set"
    fi
    # DMIC (range 0..2147483647, needs large value)
    if amixer -cDMIC info > /dev/null 2>&1; then
        amixer -cDMIC cset name='DMIC Volume' 1500000000 2> /dev/null || amixer -cDMIC sset 'DMIC' 80% 2> /dev/null || amixer -cDMIC cset name='DMIC Volume' 2147483647 2> /dev/null || true
        log_success "  DMIC mixer set"
    fi
    sudo alsactl store 2> /dev/null || true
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
    # Clean up legacy per-user WirePlumber override that shadows /etc
    # (review finding). Scope (A6): only the invoking (real) user's
    # config dir is cleaned and recorded; other users' homes are
    # intentionally untouched (their overrides, if any, are theirs to
    # remove). The config dir resolves the real user's
    # XDG_CONFIG_HOME (queried from that user's manager environment
    # via systemctl --user show-environment; strictly validated)
    # and falls back to ~/.config. Each legacy file is backed up
    # first via backup_file_manifest_aware (%N-precision timestamp
    # under $BACKUP_BASE_DIR, so same-second installs cannot
    # overwrite) with a user-scoped manifest record (user=$real_user,
    # backup_path = that timestamped copy); uninstall then restores
    # it with the owner's uid/gid instead of losing the user's
    # settings (#48). If the backup or the manifest record fails, the
    # legacy file is left in place.
    local real_user home_dir xdg_config_home try_uid queried_xdg home_real xdg_real
    real_user="$(get_real_user)"
    if [ -z "$real_user" ] || [ "$real_user" = "root" ]; then
        log_warn "  Skipping legacy per-user WirePlumber cleanup: no non-root real user (real_user='${real_user:-<empty>}')."
        return "$rc"
    fi
    log_info "Migrating only $real_user's WirePlumber overrides; other users are untouched."
    home_dir="$(getent passwd "$real_user" | cut -d: -f6)"
    if [ -z "$home_dir" ]; then
        home_dir="/home/$real_user"
    fi
    xdg_config_home="$home_dir/.config"
    try_uid="$(id -u "$real_user" 2> /dev/null || true)"
    case "$try_uid" in
        '' | *[!0-9]*) try_uid="" ;;
    esac
    # Any skipped/failed/rejected query falls back to ~/.config but
    # MUST warn: a custom XDG_CONFIG_HOME would then not be migrated
    # (silent fallback claims a clean migration that never happened).
    # No warn only when the query succeeds AND finds no line — that
    # is the default-`~/.config` case. The query is the user
    # manager's own environment (`systemctl --user
    # show-environment`, canonical for the session): a `printenv`
    # under `sudo -u` would only reflect sudo's PAM session, whose
    # environment is not imported from the user's logind session, so
    # it could miss an XDG_CONFIG_HOME the user manager carries.
    # show-environment prints one NAME=value line per variable, so
    # take the first exact `XDG_CONFIG_HOME=` prefix match.
    local xdg_query_rc=0 queried_env="" xdg_env_line="" xdg_found=0
    if [ -n "$try_uid" ] && [ -d "$CROS_RUNTIME_DIR_BASE/$try_uid" ]; then
        queried_env="$(sudo -n -u "$real_user" env XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/$try_uid" systemctl --user show-environment 2> /dev/null)" || xdg_query_rc=$?
        if [ "$xdg_query_rc" -ne 0 ]; then
            log_warn "  Could not determine $real_user's XDG_CONFIG_HOME; falling back to ~/.config/wireplumber (custom XDG locations will not be migrated)"
        else
            while IFS= read -r xdg_env_line; do
                case "$xdg_env_line" in
                    XDG_CONFIG_HOME=*)
                        queried_xdg="${xdg_env_line#XDG_CONFIG_HOME=}"
                        xdg_found=1
                        break
                        ;;
                esac
            done <<< "$queried_env"
            if [ "$xdg_found" != "1" ]; then
                : # Legitimately unset in the user session: ~/.config is correct.
            else
                case "$queried_xdg" in
                    /*) ;;
                    *) queried_xdg="" ;;
                esac
                case "/$queried_xdg/" in
                    *"/../"*) queried_xdg="" ;;
                esac
                if [ -z "$queried_xdg" ]; then
                    log_warn "  Could not determine $real_user's XDG_CONFIG_HOME; falling back to ~/.config/wireplumber (custom XDG locations will not be migrated)"
                else
                    home_real="$(realpath "$home_dir" 2> /dev/null || printf '%s' "$home_dir")"
                    xdg_real="$(realpath -m "$queried_xdg" 2> /dev/null || printf '%s' "$queried_xdg")"
                    # Accept ONLY under the realpath'd home (aligns with
                    # the lib/backup.sh writer scope check): an
                    # owned-by-user XDG dir outside the home would be
                    # rejected by the writer and abort the legacy backup,
                    # so do not select it here.
                    if [ "$xdg_real" = "$home_real" ] \
                        || [ "${xdg_real#"$home_real"/}" != "$xdg_real" ]; then
                        xdg_config_home="$queried_xdg"
                    else
                        log_warn "  Could not determine $real_user's XDG_CONFIG_HOME; falling back to ~/.config/wireplumber (custom XDG locations will not be migrated)"
                    fi
                fi
            fi
        fi
    else
        log_warn "  Could not determine $real_user's XDG_CONFIG_HOME; falling back to ~/.config/wireplumber (custom XDG locations will not be migrated)"
    fi
    local legacy legacy_force recorded_backup recorded_rc=0 post_backup post_rc=0
    local legacy_link backup_link legacy_mode backup_mode race_changed post_mode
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
        log_warn "  Found legacy per-user WirePlumber config shadowing /etc: $legacy"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Would backup & remove $legacy (shadowing /etc)"
            continue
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
        legacy_force=0
        if [ -z "$recorded_backup" ]; then
            legacy_force=1
        elif [ ! -e "$recorded_backup" ] && [ ! -L "$recorded_backup" ]; then
            legacy_force=1
        else
            legacy_link=0
            backup_link=0
            if [ -L "$legacy" ]; then legacy_link=1; fi
            if [ -L "$recorded_backup" ]; then backup_link=1; fi
            if [ "$legacy_link" != "$backup_link" ]; then
                legacy_force=1
            elif [ "$legacy_link" = "1" ]; then
                if [ "$(readlink "$legacy" 2> /dev/null || true)" != "$(readlink "$recorded_backup" 2> /dev/null || true)" ]; then
                    legacy_force=1
                fi
            elif ! cmp -s "$legacy" "$recorded_backup"; then
                legacy_force=1
            fi
            if [ "$legacy_force" = "0" ]; then
                legacy_mode="$(stat -c %a "$legacy" 2> /dev/null || true)"
                backup_mode="$(stat -c %a "$recorded_backup" 2> /dev/null || true)"
                if [ -n "$legacy_mode" ] && [ -n "$backup_mode" ] && [ "$legacy_mode" != "$backup_mode" ]; then
                    legacy_force=1
                elif { [ -z "$legacy_mode" ] || [ -z "$backup_mode" ]; } \
                    && [ -f "$legacy" ] && [ ! -L "$legacy" ] \
                    && [ -f "$recorded_backup" ] && [ ! -L "$recorded_backup" ]; then
                    # stat failed/empty on regular files: cannot
                    # prove the modes match, so fail closed as drift
                    # (force-refresh). Symlinks are governed by the
                    # readlink compare above (mode 777 both) and
                    # never drift on an empty stat.
                    legacy_force=1
                fi
            fi
        fi
        if ! backup_file_manifest_aware "$legacy" "audio" "$legacy_force" "$real_user"; then
            log_warn "  Backup failed; leaving $legacy in place (possible symlinked ~/.config/home outside the recorded user's home; it will keep shadowing the new config)"
            rc=1
            continue
        fi
        # Race guard (A10): between the cmp/backup above and the rm
        # below, the user (or another process) may rewrite the legacy
        # file; deleting it would lose those edits unrestored.
        # Re-verify against the backup recorded for THIS target
        # (manifest read, not BACKUP_LAST_PATH: on a first-wins aware
        # return BACKUP_LAST_PATH keeps a PREVIOUS target's value).
        # Any drift: leave the file, count the failure, move on.
        post_rc=0
        post_backup="$(manifest_recorded_backup_path "$legacy")" || post_rc=$?
        if [ "$post_rc" -eq 2 ] || [ -z "$post_backup" ] || { [ ! -e "$post_backup" ] && [ ! -L "$post_backup" ]; }; then
            log_warn "  Backed up $legacy but cannot verify it is unchanged (recorded backup unavailable); leaving it in place"
            rc=1
            continue
        fi
        race_changed=0
        if [ -L "$legacy" ] || [ -L "$post_backup" ]; then
            if [ ! -L "$legacy" ] || [ ! -L "$post_backup" ] \
                || [ "$(readlink "$legacy" 2> /dev/null || true)" != "$(readlink "$post_backup" 2> /dev/null || true)" ]; then
                race_changed=1
            fi
        elif ! cmp -s "$legacy" "$post_backup"; then
            race_changed=1
        fi
        # Mode-only drift (chmod) since the backup: same compare as
        # the force-refresh path above — contents can be identical
        # while the mode the backup captured is no longer the mode
        # on disk, so treat it as changed (warn + leave + fail).
        if [ "$race_changed" = "0" ]; then
            legacy_mode="$(stat -c %a "$legacy" 2> /dev/null || true)"
            post_mode="$(stat -c %a "$post_backup" 2> /dev/null || true)"
            if [ -n "$legacy_mode" ] && [ -n "$post_mode" ] && [ "$legacy_mode" != "$post_mode" ]; then
                race_changed=1
            elif { [ -z "$legacy_mode" ] || [ -z "$post_mode" ]; } \
                && [ -f "$legacy" ] && [ ! -L "$legacy" ] \
                && [ -f "$post_backup" ] && [ ! -L "$post_backup" ]; then
                # stat failed/empty on regular files: cannot prove
                # unchanged, so fail closed as drift (warn + leave +
                # fail below). Symlinks: readlink above governs
                # (mode 777 both); empty stat must not false-drift.
                race_changed=1
            fi
        fi
        if [ "$race_changed" = "1" ]; then
            log_warn "  $legacy changed during backup; leaving the new content in place (re-run --install to migrate it)"
            rc=1
            continue
        fi
        # Remove as the owning user to avoid root-owned leftover
        if sudo -u "$real_user" rm -f "$legacy" 2> /dev/null || sudo rm -f "$legacy" 2> /dev/null; then
            log_success "  Removed legacy per-user config $legacy (backup recorded in install manifest)"
        else
            log_warn "  Backed up but could not remove $legacy"
            rc=1
        fi
    done
    return "$rc"
}

install_audio() {
    log_section "Installing AVS Audio for HP Chromebook 13 G1 (Chell)"

    check_dmi_board || true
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

    log_step 1 5 "Fixing UCM fallbacks & PCM indices..."
    if ! fix_ucm_fallbacks; then
        log_error "UCM fallback symlinks could not be created; aborting install."
        return 1
    fi
    if ! fix_ucm_pcm_index; then
        log_error "UCM PCM indices are not usable for this kernel; aborting install (run --check)."
        return 1
    fi

    log_step 2 5 "Deploying WirePlumber configs..."
    if ! deploy_wireplumber; then
        log_error "WirePlumber deployment incomplete (steps already applied: UCM fixes, recorded backups); run --uninstall to roll back, then retry"
        return 1
    fi

    log_step 3 5 "Initializing ALSA controls..."
    # asound.state was snapshotted before any mutation (top of this
    # function), so uninstall can restore the pre-install mixer state.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "sudo alsactl init"
    else
        sudo alsactl init 2>&1 | head -n 20 || true
        fix_mixers
    fi

    log_step 4 5 "Restarting PipeWire & WirePlumber..."
    local real_user real_uid ssm_sink wp_status wp_names sink_section restarted=0 prior_default prior_name prior_desc restart_rc=0 pin_done=0
    real_user="$(get_real_user)"
    real_uid="$(get_real_user_uid)"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would snapshot ALSA state, prior wpctl default, and pin SSM4567 sink if found"
        log_dryrun "Restart PipeWire & WirePlumber for user $real_user (UID: $real_uid)"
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
                # Restart was attempted and failed. Warn (previously
                # the explicit-user branch silently swallowed this).
                # Pre-existing observable behavior preserved: for an
                # explicit user restarted was forced to 1 even on
                # failure (the old `|| true` branch), so the
                # poll/snapshot/pin below still run best-effort; only
                # the empty-user fallback keeps its honest 0.
                log_warn "Could not restart PipeWire/WirePlumber for ${real_user:-the current session}; the audio session may stay down until next login."
                if [ -n "$real_user" ]; then
                    restarted=1
                fi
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
                wp_names="$(wpctl_as_real_user 1 status -n)" || true
                if wpctl_sinks_section "$wp_names" | grep -qi "ssm4567"; then
                    break
                fi
                sleep 1
            done
            wp_names="$(wpctl_as_real_user 1 status -n)" || true
            wp_status="$(wpctl_as_real_user 1 status)" || true
            sink_section="$(wpctl_sinks_section "$wp_names")"
            if [ -z "$sink_section" ]; then
                sink_section="$(wpctl_sinks_section "$wp_status")"
            fi
            # Best-effort: lock default sink to SSM4567 HiFi to clear stale
            # stereo-fallback. Takes the first sink in the Sinks section.
            ssm_sink="$(printf '%s\n' "$sink_section" | grep -i "ssm4567" | head -n1 | sed -E 's/^[^0-9]*([0-9]+)\..*/\1/')"
            case "$ssm_sink" in '' | *[!0-9]*) ssm_sink="" ;; esac
            if [ -n "$ssm_sink" ]; then
                # Snapshot the current (pre-pin) default first (#48):
                # first-wins sidecar, restored by uninstall. Books
                # are kept before wpctl set-default persists the pin.
                # A snapshot rc!=0 (capture/write failure) SKIPS the
                # pin: pinning blind would irreversibly replace the
                # previous default with nothing to restore from.
                prior_default="$(wpctl_default_sink_id "$wp_status")"
                if [ -z "$prior_default" ]; then
                    prior_default="$(wpctl_default_sink_id "$wp_names")"
                fi
                # Node name (status -n) is the durable identity; the
                # friendly description (plain status) is captured too
                # as the secondary restore key. (When status -n has
                # no marked sink, the plain-status name helper result
                # is also the legacy fallback for line 2.)
                prior_name="$(wpctl_default_sink_name "$wp_names")"
                prior_desc="$(wpctl_default_sink_name "$wp_status")"
                if [ -z "$prior_name" ]; then
                    prior_name="$prior_desc"
                fi
                if ! snapshot_wpctl_default "$prior_default" "$prior_name" "$real_user" "$prior_desc"; then
                    log_warn "Could not capture previous default sink; SSM4567 will NOT be pinned and uninstall will not restore the previous default."
                elif wpctl_set_default "$ssm_sink"; then
                    pin_done=1
                    log_info "Pinned default sink to SSM4567 ($ssm_sink)."
                else
                    log_warn "SSM4567 sink $ssm_sink found, but set-default failed; leaving default unchanged."
                    # The pin did not happen, so a sidecar written by
                    # THIS run must not linger as a restore trap
                    # (first-wins would keep it and a later uninstall
                    # would "restore" over a default we never
                    # replaced). A pre-existing sidecar stays.
                    if [ "${WPCTL_SIDECAR_CREATED:-0}" = "1" ]; then
                        local pin_sidecar
                        # Actual path snapshot recorded (it resolves
                        # an empty user itself); fall back to the
                        # default for $real_user only if unset.
                        pin_sidecar="${WPCTL_SIDECAR_PATH:-}"
                        [ -n "$pin_sidecar" ] || pin_sidecar="$(wpctl_default_sidecar "$real_user")"
                        if ! sudo rm -f "$pin_sidecar" 2> /dev/null; then
                            log_warn "Could not remove the just-snapshotted wpctl default sidecar $pin_sidecar (pin failed); it remains and may need manual removal, and uninstall may restore a default this run never replaced."
                        else
                            log_warn "Removed the just-snapshotted wpctl default sidecar (pin failed); uninstall will not restore a previous default."
                        fi
                    fi
                fi
            elif [ -z "$sink_section" ]; then
                log_warn "No default sink captured (session may be unavailable or no default set); SSM4567 pin skipped — uninstall will not restore a previous default."
            else
                log_info "SSM4567 sink not found, leaving default unchanged."
            fi
            if [ "$restart_rc" = "1" ]; then
                log_warn "PipeWire/WirePlumber restart may have failed; polling existing session."
            else
                log_success "PipeWire & WirePlumber restarted."
            fi
        else
            log_info "No active user session; changes will take effect after next login/reboot."
        fi
    fi

    log_step 5 5 "Verifying..."
    if [ "${DRY_RUN:-0}" != "1" ]; then
        if LC_ALL=C aplay -l 2> /dev/null | grep -q "SSM4567"; then
            log_success "ALSA card 'SSM4567' present."
        fi
        # NOTE: when run via sudo, bare `wpctl status` sees root's (empty)
        # session; wpctl_as_real_user queries the real user's session.
        wp_status="$(wpctl_as_real_user 1 status)" || true
        wp_names="$(wpctl_as_real_user 1 status -n)" || true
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
        log_info "Test: speaker-test -D plughw:SSM4567,0 -c2 -l1  (or pw-play /usr/share/sounds/alsa/Front_Left.wav)"
    fi

    if [ "${DRY_RUN:-0}" != "1" ] && [ "$pin_done" != "1" ]; then
        log_warn "SSM4567 default sink was not pinned this run (see warnings above); uninstall will not restore a previous default for this run."
    fi
    log_success "AVS audio configuration complete! 🔊"
}

main() {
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
        install) install_audio ;;
        check) check_audio_status ;;
        uninstall) uninstall_audio ;;
    esac
}

# Allow the hermetic tests to source the functions without running the CLI.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
