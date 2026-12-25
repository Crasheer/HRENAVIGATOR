#!/bin/sh
# hrenvpn-xray: active-tunnel availability watchdog.
# Checks the active connection every 30 seconds and, when it stops answering,
# triggers a forced speedtest run to pick an available fastest server.
# Cron starts this every minute; the lock keeps a single loop instance alive.

. /opt/etc/hrenvpn-xray/lib.sh
. /opt/etc/hrenvpn-xray/ops.sh

wlock="$HX_RUN/watchdog.lock"
if ! mkdir "$wlock" 2>/dev/null; then
    if [ -d "$wlock" ] && [ ! -f "$wlock/pid" ]; then
        sleep 1 2>/dev/null || true
    fi
    wpid=$(cat "$wlock/pid" 2>/dev/null)
    case "$wpid" in
        ''|*[!0-9]*) wpid="" ;;
    esac
    if [ -n "$wpid" ] && kill -0 "$wpid" 2>/dev/null; then
        exit 0
    fi
    rm -rf "$wlock" 2>/dev/null
    mkdir "$wlock" 2>/dev/null || exit 0
fi
printf '%s\n' "$$" > "$wlock/pid" 2>/dev/null

cleanup() {
    rm -rf "$wlock" 2>/dev/null
}
trap cleanup EXIT INT TERM

case "${1:-loop}" in
    once)
        hx_health_tick
        exit $?
        ;;
    loop)
        while :; do
            hx_health_tick
            sleep "$HX_HEALTH_INTERVAL" 2>/dev/null || sleep 30
        done
        ;;
    *)
        echo "Usage: $0 [once]" >&2
        exit 2
        ;;
esac
