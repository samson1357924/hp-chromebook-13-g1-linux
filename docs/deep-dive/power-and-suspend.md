# Power & Suspend

Chell exposes `[s2idle] deep` (s2idle default, deep available; no hardware S0ix Modern Standby) — `cat /sys/power/mem_sleep` shows `[s2idle] deep`.

- TLP profile: `power/tlp/99-hp-chell.conf`
- Modprobe: `power/modprobe.d/99-hp-chell-power.conf` (i915 psr/fbc/dc)
- Lid: `power/systemd/logind.conf.d/99-hp-chell-lid.conf`
- Battery limit: `ec/systemd/c640-battery-limit.service` (90% default,
  configurable via `/etc/default/c640-battery-limit` `BATTERY_LIMIT=85` —
  restart a running daemon with `sudo systemctl restart c640-battery-limit`;
  enable via `./ec/install-ec.sh --enable-battery-limit 85`; edit the
  root-only config with `sudoedit /etc/default/c640-battery-limit`)
  — `Restart=always` covers crashes, not explicit `systemctl stop`
  (stop is intentional maintenance). Keep the config to single-line
  assignments; unsupported syntax warns and skips resume evaluation. The
  installer, by contrast, refuses unsupported EnvironmentFile syntax and
  leaves the file unmodified — distinct from resume deferral, which leaves
  the active daemon authoritative.
  At startup the daemon snapshots its normalized limit in
  `/run/c640-battery-limit/limit`; resume evaluation requires this snapshot
  to match the config, so config edits or deletion take effect after restart.
  The daemon also publishes its systemd invocation ID in
  `/run/c640-battery-limit/invocation`. The installer verifies that this marker
  belongs to the freshly restarted active, enabled service and that the exact
  limit snapshot matches the requested percentage before claiming it is
  effective. A missing/stale marker or mismatched limit fails installation;
  inspect `systemctl cat c640-battery-limit.service` (including drop-ins) and
  `journalctl -u c640-battery-limit` rather than removing local overrides.
  For a manual battery-full/battery-idle mode, stop the service first, then run the
  chosen command and check its result. Stopping attempts to restore automatic
  charging on a best-effort basis; successful `systemctl stop` alone does not
  confirm that restoration. While the service is inactive (or its state
  cannot be confirmed), the sleep hook stands down instead of re-evaluating,
  so a manually set `battery-full`/`battery-idle` persists across resume.
- Keyboard backlight follow idle (opt-in): `power/kbd-follow-idle.sh` +
  `power/systemd/user/kbd-backlight-follow-idle.service`
  — enabled via `./ec/install-ec.sh --enable-kbd-follow-idle`
  (user service, monitors `org.gnome.ScreenSaver` ActiveChanged,
  dims to 0 on idle, restores on wake). Disabled by default in repo;
  directly enabled on this machine.
