#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# lib/logger.sh - Structured Terminal & File Logger for HP Chromebook 13 G1 Linux Enablement

# Avoid multiple inclusions
if [ -n "${_LIB_LOGGER_SH_LOADED:-}" ]; then
    return 0
fi
_LIB_LOGGER_SH_LOADED=1

LOG_FILE="${LOG_FILE:-/tmp/cros-linux-setup.log}"
# If log file is not writable (e.g., after sudo chown or reboot with stale perms),
# fall back to per-user temp to avoid "Permission denied" noise in daemon (systemd).
# Use ${UID:-$(id -u)} for dash/sh compatibility and avoid symlink attacks via predictable /tmp.
if [ -e "$LOG_FILE" ] && [ ! -w "$LOG_FILE" ]; then
    LOG_FILE="/tmp/cros-linux-setup-${UID:-$(id -u)}.log"
fi
# Mitigate symlink attack on predictable /tmp path: refuse if LOG_FILE is a symlink
if [ -L "$LOG_FILE" ]; then
    LOG_FILE="/tmp/cros-linux-setup-${UID:-$(id -u)}-$$.log"
fi

# Color codes. These hold the ACTUAL ESC byte ($'\033' ANSI-C quoting),
# not the two-character "\033" sequence: output goes through printf
# '%s' (never echo -e), so an escape sequence embedded in a log
# MESSAGE is printed literally instead of being re-expanded by the
# shell (log forging via a crafted username containing "\n" etc.).
CLR_RESET=$'\033[0m'
CLR_BOLD=$'\033[1m'
CLR_RED=$'\033[1;31m'
CLR_GREEN=$'\033[1;32m'
CLR_YELLOW=$'\033[1;33m'
CLR_BLUE=$'\033[1;34m'
CLR_CYAN=$'\033[1;36m'
CLR_MAGENTA=$'\033[1;35m'

# Remove terminal control characters and line breaks from untrusted fields.
# A literal tab remains useful for formatting; DEL is removed too.
_log_sanitize() {
    # Bash strings cannot contain NUL. Byte ranges leave UTF-8 intact.
    local LC_ALL=C controls=$'[\001-\010\012-\037\177]'
    printf '%s' "${1//$controls/}"
}

_log_write() {
    local level="$1"
    local color="$2"
    local symbol="$3"
    shift 3
    local msg="$*"
    msg="$(_log_sanitize "$msg")"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Terminal output. The message is a printf ARGUMENT (%s), never
    # part of the format and never passed through echo -e, so literal
    # backslash escapes or % in the message print verbatim on one
    # line; the colour bytes come from the CLR_* variables above.
    printf '%s%s[%s]%s %s\n' "$color" "$CLR_BOLD" "$symbol" "$CLR_RESET" "$msg" >&2

    # File output (strip ANSI colors). Same %s discipline: message
    # bytes are stored literally, never escape-re-expanded.
    if [ -n "$LOG_FILE" ]; then
        mkdir -p "$(dirname "$LOG_FILE")" 2> /dev/null || true
        printf '[%s] [%s] %s\n' "$timestamp" "$level" "$msg" >> "$LOG_FILE" 2> /dev/null || true
    fi
}

log_info() {
    _log_write "INFO" "$CLR_BLUE" "INFO" "$*"
}

log_success() {
    _log_write "SUCCESS" "$CLR_GREEN" "OK" "$*"
}

log_warn() {
    _log_write "WARN" "$CLR_YELLOW" "WARN" "$*"
}

log_error() {
    _log_write "ERROR" "$CLR_RED" "FAIL" "$*"
}

log_dryrun() {
    _log_write "DRY-RUN" "$CLR_MAGENTA" "DRY-RUN" "$*"
}

log_step() {
    local step_num="$1"
    local total_steps="$2"
    shift 2
    local msg="$*"
    step_num="$(_log_sanitize "$step_num")"
    total_steps="$(_log_sanitize "$total_steps")"
    msg="$(_log_sanitize "$msg")"
    printf '\n%s%s===> [%s/%s] %s%s\n' "$CLR_CYAN" "$CLR_BOLD" "$step_num" "$total_steps" "$msg" "$CLR_RESET" >&2
    if [ -n "$LOG_FILE" ]; then
        mkdir -p "$(dirname "$LOG_FILE")" 2> /dev/null || true
        printf '\n=== [%s/%s] %s ===\n' "$step_num" "$total_steps" "$msg" >> "$LOG_FILE" 2> /dev/null || true
    fi
}

log_section() {
    local msg="$*"
    msg="$(_log_sanitize "$msg")"
    printf '\n%s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$CLR_BOLD" "$CLR_RESET" >&2
    printf '%s  %s%s\n' "$CLR_BOLD" "$msg" "$CLR_RESET" >&2
    printf '%s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$CLR_BOLD" "$CLR_RESET" >&2
}
