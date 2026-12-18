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
# code execution, and a syntax error or an `exit` line in it could kill
# the hook under dash. A single awk pass reads the supported, single-line
# subset (including whitespace and whole-value quotes). It is not a full
# systemd EnvironmentFile parser. Unsupported constructs warn and skip
# evaluation so the active daemon remains authoritative. Invalid nonempty
# values warn and skip evaluation, preserving the active daemon's
# current limit.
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
            config_file=/etc/default/c640-battery-limit
            config_state=missing
            config_result=""
            if [ -f "${config_file}" ] && [ ! -L "${config_file}" ] && [ -r "${config_file}" ]; then
                if config_result=$(LC_ALL=C awk '
                    function unsupported() { bad = 1 }
                    {
                        line = $0
                        if (index(line, sprintf("%c", 0)) ||
                            index(line, "\357\273\277")) {
                            unsupported()
                        }
                        if (substr(line, length(line), 1) == "\r") {
                            line = substr(line, 1, length(line) - 1)
                        }
                        if (index(line, "\r")) unsupported()
                        if (substr(line, length(line), 1) == "\\") unsupported()

                        text = line
                        sub(/^[ \t]*/, "", text)
                        if (text == "" || text ~ /^[#;]/) next
                        eq = index(text, "=")
                        if (!eq) next
                        key = substr(text, 1, eq - 1)
                        sub(/[ \t]*$/, "", key)
                        sub(/^[ \t]*/, "", key)
                        value = substr(text, eq + 1)
                        sub(/^[ \t]*/, "", value)
                        sub(/[ \t]*$/, "", value)

                        # Quotes cannot span physical lines in the supported
                        # subset. In double quotes, a backslash protects the
                        # next character; single quotes are literal there.
                        quote = ""
                        escaped = 0
                        for (i = 1; i <= length(value); i++) {
                            char = substr(value, i, 1)
                            if (quote == "\"") {
                                if (escaped) escaped = 0
                                else if (char == "\\") escaped = 1
                                else if (char == "\"") quote = ""
                            } else if (quote == "\047") {
                                if (char == "\047") quote = ""
                            } else if (char == "\"" || char == "\047") {
                                quote = char
                            }
                        }
                        if (quote != "" || escaped) unsupported()

                        if (key == "BATTERY_LIMIT" && index(value, "\\")) unsupported()
                        first = substr(value, 1, 1)
                        if (first == "\"" || first == "\047") {
                            quote_pos = 0
                            escaped = 0
                            for (i = 2; i <= length(value); i++) {
                                char = substr(value, i, 1)
                                if (first == "\"" && escaped) escaped = 0
                                else if (first == "\"" && char == "\\") escaped = 1
                                else if (char == first) {
                                    quote_pos = i
                                    break
                                }
                            }
                            if (!quote_pos) unsupported()
                            else {
                                tail = substr(value, quote_pos + 1)
                                if (tail ~ /[^ \t]/) unsupported()
                                if (key == "BATTERY_LIMIT") {
                                    latest = substr(value, 2, quote_pos - 2)
                                }
                            }
                        } else if (key == "BATTERY_LIMIT") {
                            if (index(value, "\"") || index(value, "\047")) unsupported()
                            latest = value
                        }
                    }
                    END {
                        if (bad) exit 1
                        printf "X%s", latest
                    }
                ' "${config_file}" 2> /dev/null); then
                    config_state=supported
                    raw=${config_result#X}
                else
                    config_state=unsupported
                fi
            elif [ -f "${config_file}" ] || [ -L "${config_file}" ] || [ -r "${config_file}" ]; then
                config_state=unsupported
            fi
            if [ "${config_state}" = unsupported ]; then
                printf '%s\n' "c640-ec-sleep: unsupported or unreadable /etc/default/c640-battery-limit format; skipping resume evaluation so the active daemon remains authoritative" >&2
            else
                if [ "${config_state}" = missing ]; then
                    raw=""
                fi
                invalid_limit=0
                case "${raw}" in
                    '') ;;
                    *[!0-9]* | ????*)
                        invalid_limit=1
                        ;;
                    *)
                        normalized="${raw}"
                        while :; do
                            case "${normalized}" in
                                0?*) normalized=${normalized#0} ;;
                                *) break ;;
                            esac
                        done
                        if [ "${normalized}" -lt 20 ] || [ "${normalized}" -gt 95 ]; then
                            invalid_limit=1
                        else
                            limit="${normalized}"
                        fi
                        ;;
                esac
                if [ "${invalid_limit}" -eq 1 ]; then
                    printf '%s\n' "c640-ec-sleep: invalid BATTERY_LIMIT '${raw}' in /etc/default/c640-battery-limit; skipping resume evaluation so the active daemon remains authoritative" >&2
                else
                    # Holding this lock across the final active check and
                    # evaluation lets ExecStopPost restore auto afterwards.
                    snapshot=/run/c640-battery-limit/limit
                    (
                        if ! { exec 9< /run/c640-battery-limit && flock -n -x 9; } 2> /dev/null; then
                            printf '%s\n' "c640-ec-sleep: resume lock unavailable; skipping evaluation" >&2
                        elif [ ! -f "${snapshot}" ] || [ -L "${snapshot}" ] || ! printf '%s\n' "${limit}" | cmp -s - "${snapshot}"; then
                            printf '%s\n' "c640-ec-sleep: captured limit is missing, unreadable, or does not match configured limit '${limit}'; skipping resume evaluation so the active daemon remains authoritative" >&2
                        elif ! /usr/bin/systemctl is-active --quiet c640-battery-limit.service; then
                            : # service stopped since the initial gate while parsing; stand down (see header)
                        else
                            # Bound the evaluation with timeout(1) when
                            # available (TERM after 10s, KILL after 2s grace);
                            # a timeout is an ordinary eval failure below.
                            # The hook still always exits 0. The internal
                            # flag keeps the CLI will-reapply guidance quiet.
                            eval_rc=0
                            if command -v timeout > /dev/null 2>&1; then
                                C640_BATTERY_EVAL_INTERNAL=1 timeout -k 2s 10s /usr/local/bin/c640-ec-control battery-eval "${limit}" || eval_rc=$?
                            else
                                echo "c640-ec-sleep: timeout unavailable, skipping battery evaluation" >&2
                                eval_rc=127
                            fi
                            if [ "${eval_rc}" -ne 0 ]; then
                                # Surface failures to the journal, but never fail the hook.
                                echo "c640-ec-sleep: battery-eval failed (limit ${limit}%); charge state not confirmed on resume" >&2
                            fi
                        fi
                    ) || true
                fi
            fi
        fi
        ;;
    *) ;;
esac

exit 0
