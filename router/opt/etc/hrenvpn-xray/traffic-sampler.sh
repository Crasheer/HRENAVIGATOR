#!/bin/sh
# hrenvpn-xray: continuous traffic sampler for the 3-minute online graph.
# Started by S99hrenvpn-xray (and kept alive by its per-minute cron start):
# samples the active Xray/WAN counters every 2 seconds and keeps a ring buffer
# in /tmp/hrenvpn-xray/traffic.history, so the panel graph shows the last
# 3 minutes immediately after the page is opened instead of starting empty.
# Usage: traffic-sampler.sh [loop|once]

DIR=$(CDPATH= cd -- "$(dirname "$0")" 2>/dev/null && pwd) || DIR="/opt/etc/hrenvpn-xray"
. "$DIR/lib.sh"
. "$DIR/ops.sh"

SINTERVAL="${HX_TRAFFIC_INTERVAL:-2}"
case "$SINTERVAL" in ''|*[!0-9]*|0) SINTERVAL=2 ;; esac
spidfile="$HX_RUN/traffic-sampler.pid"
slock="$spidfile.d"

if ! mkdir "$slock" 2>/dev/null; then
    if [ -d "$slock" ] && [ ! -f "$spidfile" ]; then
        sleep 1 2>/dev/null || true
    fi
    spid=$(cat "$spidfile" 2>/dev/null)
    case "$spid" in ''|*[!0-9]*) spid="" ;; esac
    if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then
        exit 0
    fi
    rm -rf "$slock" 2>/dev/null
    mkdir "$slock" 2>/dev/null || exit 0
fi
printf '%s\n' "$$" > "$spidfile" 2>/dev/null

cleanup() {
    rm -f "$spidfile" 2>/dev/null
    rm -rf "$slock" 2>/dev/null
}
on_signal() {
    cleanup
    exit 0
}
trap cleanup EXIT
trap on_signal INT TERM HUP

case "${1:-loop}" in
    once)
        hx_traffic_sampler_tick
        exit $?
        ;;
    loop)
        while :; do
            hx_traffic_sampler_tick || true
            sleep "$SINTERVAL" 2>/dev/null || sleep 2
        done
        ;;
    *)
        echo "Usage: $0 [loop|once]" >&2
        exit 2
        ;;
esac
