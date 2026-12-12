#!/bin/sh
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# /usr/lib/systemd/system-sleep/c640-ec-sleep.sh
#
# HP Chromebook 13 G1 (Google Chell) — Instant battery charge control re-evaluation on resume.
#
# Why: During suspend (s2idle/deep), userspace polling is frozen. While the ChromeOS EC keeps
# its hardware state across S3, re-evaluating immediately upon resume ensures zero-window
# protection if the AC state changed or if charge control requires re-assertion.
#
# The limit is parsed from /etc/default/c640-battery-limit below, never
# executed: this hook runs as root, so sourcing that file would be root
# code execution, and a syntax error or an `exit` line in it would kill
# the hook under dash. Parsing also matches systemd's EnvironmentFile
# handling, which accepts values such as `BATTERY_LIMIT= 85` that a
# shell assignment reading would not. Only the last BATTERY_LIMIT=
# assignment is read; CR, trailing whitespace and surrounding quotes
# are stripped, the value is validated as a 20-95 percent, and any
# other content falls back to 90 with a stderr warning.
#
# Re-evaluation runs only while c640-battery-limit.service is active.
# If it is not currently running (stopped, disabled and never started,
# failed, not-found, or state unconfirmable), this hook stands down so
# a manual battery-full or battery-idle issued after stopping the
# service persists across resume. Standing down on an unconfirmable
# state is safe: a running daemon re-evaluates within one interval,
# and the EC charge state persists across suspend.
# This hook always exits 0: resume must not fail boot.

case "${1}" in
    post)
        if ! /usr/bin/systemctl is-active --quiet c640-battery-limit.service; then
            : # not active/unconfirmable: stand down (see header)
        elif [ -x "/usr/local/bin/c640-ec-control" ]; then
            # Parse (do not source) the user-configured limit: see the
            # header comment. Default is 90.
            limit=90
            raw=""
            if [ -r /etc/default/c640-battery-limit ]; then
                # Last BATTERY_LIMIT= line wins, as with systemd's
                # EnvironmentFile parser; take the rest of that line.
                # The second sed strips trailing whitespace (including
                # a CRLF file's CR) in a single pass, then one pair of
                # surrounding quotes is stripped below.
                raw=$(sed -n 's/^[[:space:]]*BATTERY_LIMIT[[:space:]]*=[[:space:]]*//p' /etc/default/c640-battery-limit 2> /dev/null | sed 's/[[:space:]]*$//' | tail -n 1)
                case "${raw}" in
                    \"*\")
                        raw=${raw#\"}
                        raw=${raw%\"}
                        ;;
                    \'*\')
                        raw=${raw#\'}
                        raw=${raw%\'}
                        ;;
                    *) ;;
                esac
            fi
            case "${raw}" in
                '')
                    # Absent or empty: keep the 90 default silently,
                    # matching the daemon's ${BATTERY_LIMIT:-90}.
                    ;;
                *[!0-9]* | ????*)
                    # Not 1-3 digits: rejected by pattern before any
                    # arithmetic test, so over-long digit strings
                    # cannot overflow `[ -lt ]`. Warn naming the
                    # value and keep the default. The file content
                    # is inert here: `$(...)`, backticks and other
                    # shell syntax in it are never executed.
                    printf '%s\n' "c640-ec-sleep: ignoring invalid BATTERY_LIMIT '${raw}' in /etc/default/c640-battery-limit; using default 90" >&2
                    ;;
                *)
                    # Digits only, at most 3 long: strip leading
                    # zeros with a loop (POSIX sh has no 10# base
                    # prefix), then range-check with integer tests.
                    normalized="${raw}"
                    while :; do
                        case "${normalized}" in
                            0?*) normalized=${normalized#0} ;;
                            *) break ;;
                        esac
                    done
                    if [ "${normalized}" -lt 20 ] || [ "${normalized}" -gt 95 ]; then
                        printf '%s\n' "c640-ec-sleep: ignoring invalid BATTERY_LIMIT '${raw}' in /etc/default/c640-battery-limit; using default 90" >&2
                    else
                        limit="${normalized}"
                    fi
                    ;;
            esac
            # Surface failures to the journal (stderr) instead of
            # discarding them, but never fail the sleep hook itself:
            # resume must not fail boot.
            if ! /usr/local/bin/c640-ec-control battery-eval "${limit}"; then
                echo "c640-ec-sleep: battery-eval failed (limit ${limit}%); charge state not confirmed on resume" >&2
            fi
        fi
        ;;
    *) ;;
esac

exit 0
