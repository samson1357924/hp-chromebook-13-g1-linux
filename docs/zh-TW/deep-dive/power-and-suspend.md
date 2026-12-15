<!-- markdownlint-disable MD013 -->

# 電源與休眠

Chell 暴露 `[s2idle] deep`（s2idle 預設，deep 可用；無硬體 S0ix Modern Standby）— `cat /sys/power/mem_sleep` 顯示 `[s2idle] deep`。

- TLP 設定：`power/tlp/99-hp-chell.conf`
- Modprobe：`power/modprobe.d/99-hp-chell-power.conf` (i915 psr/fbc/dc)
- Lid：`power/systemd/logind.conf.d/99-hp-chell-lid.conf`
- 電池上限：`ec/systemd/c640-battery-limit.service`（預設 90%，可透過 `/etc/default/c640-battery-limit` `BATTERY_LIMIT=85` 設定，執行中的 daemon 需以 `sudo systemctl restart c640-battery-limit` 重啟才會套用；透過 `./ec/install-ec.sh --enable-battery-limit 85` 啟用；此 root-only 設定檔請使用 `sudoedit /etc/default/c640-battery-limit` 編輯）— `Restart=always` 僅處理崩潰，不處理明確的 `systemctl stop`（stop 為預期的維護操作）。設定檔請使用單行指派；不支援的語法會發出警告並略過喚醒時的評估。daemon 啟動時會將正規化後的上限快照寫入 `/run/c640-battery-limit/limit`；喚醒評估要求此快照與設定一致，因此修改或刪除設定檔後需重啟服務才會生效。daemon 接著會將 systemd `INVOCATION_ID` 原子寫入 `/run/c640-battery-limit/invocation`。安裝程式會確認標記屬於剛重新啟動且仍為 active、enabled 的服務，並比對精確的上限快照後才宣稱設定生效；標記缺失／過期或上限不符時安裝會失敗。請檢查 `systemctl cat c640-battery-limit.service`（包含 drop-ins）與 `journalctl -u c640-battery-limit`，不要自行刪除本機覆寫。若要手動使用 `battery-full`/`battery-idle`，請先停止服務，再執行所選命令並檢查其結果。停止服務只會盡力恢復自動充電；即使 `systemctl stop` 成功，也不代表已確認恢復。
- 鍵盤背光跟隨閒置（選用）：`power/kbd-follow-idle.sh` + `power/systemd/user/kbd-backlight-follow-idle.service` — 透過 `./ec/install-ec.sh --enable-kbd-follow-idle` 啟用（user service，監聽 `org.gnome.ScreenSaver` ActiveChanged，閒置時調暗至 0，喚醒時還原）。預設在 repo 停用；本機已直接啟用。
