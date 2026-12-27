#!/bin/sh
# hrenvpn-xray: periodic auto speedtest + fastest server selection.
# Run from cron every minute and spawned on demand; skips when not due.
# Optional first argument: failover (forced run after watchdog health failure).

mode="${1:-schedule}"
case "$mode" in
    schedule|failover) ;;
    *) echo "Usage: $0 [failover]" >&2; exit 2 ;;
esac

. /opt/etc/hrenvpn-xray/lib.sh
. /opt/etc/hrenvpn-xray/ops.sh

# Heartbeat runs every cron minute even when auto-selection is not due.
hx_router_heartbeat || true

alock="$HX_RUN/auto-select.lock"
if mkdir "$alock" 2>/dev/null; then
    now_ts > "$alock/ts" 2>/dev/null
else
    sts=$(cat "$alock/ts" 2>/dev/null || echo 0)
    case "$sts" in ''|*[!0-9]*) sts=0 ;; esac
    now=$(now_ts)
    if [ $((now - sts)) -gt 1800 ] 2>/dev/null; then
        rm -rf "$alock" 2>/dev/null
        if mkdir "$alock" 2>/dev/null; then
            now_ts > "$alock/ts" 2>/dev/null
        else
            exit 0
        fi
    else
        exit 0
    fi
fi

cleanup() {
    rm -rf "$alock" "$HX_RUN/auto-select.progress" 2>/dev/null
    rm -f "$HX_RUN"/auto-select.res.*.json "$HX_RUN"/.auto-progress.* 2>/dev/null
}
trap cleanup EXIT INT TERM

hx_auto_select_run "$mode"
rc=$?
cleanup
exit "$rc"
