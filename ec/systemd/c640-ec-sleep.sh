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

case "$1" in
    post)
        if [ -x "/usr/local/bin/c640-ec-control" ]; then
            # Respect user-configured limit in /etc/default/c640-battery-limit
            # shellcheck disable=SC1091
            set -a
            [ -f /etc/default/c640-battery-limit ] && . /etc/default/c640-battery-limit 2> /dev/null || true
            set +a
            # Surface failures to the journal (stderr) instead of
            # discarding them, but never fail the sleep hook itself:
            # resume must not fail boot.
            if ! /usr/local/bin/c640-ec-control battery-eval "${BATTERY_LIMIT:-90}"; then
                echo "c640-ec-sleep: battery-eval failed (limit ${BATTERY_LIMIT:-90}%); charge state not confirmed on resume" >&2
            fi
        fi
        ;;
esac

exit 0
