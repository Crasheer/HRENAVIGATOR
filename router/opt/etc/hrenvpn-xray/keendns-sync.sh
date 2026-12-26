#!/bin/sh
# hrenvpn-xray: keep KeenDNS HTTP proxy upstreams on the panel's LAN address.
# Keenetic "Published services" / KeenDNS can save upstream 127.0.0.1:<panel port>
# (for example when copied from another local service). The panel listens only on
# HX_LISTEN_IP, not loopback, so such a proxy returns 502 Bad Gateway.
# This periodic job rewrites only proxy entries that point to loopback on the
# panel's own port, preserves everything else and saves the router configuration.
set -u

. /opt/etc/hrenvpn-xray/lib.sh
[ -r /opt/etc/hrenvpn-xray/panel.conf ] || exit 0
# shellcheck disable=SC1091
. /opt/etc/hrenvpn-xray/panel.conf

case "${HX_LISTEN_IP:-}" in
    ''|0.0.0.0|.*|*.|*..*|*[!0-9.]*) exit 0 ;;
esac
case "${HX_LISTEN_PORT:-}" in
    ''|*[!0-9]*) exit 0 ;;
esac
[ "$HX_LISTEN_PORT" -ge 1 ] && [ "$HX_LISTEN_PORT" -le 65535 ] || exit 0
# Nothing to fix if the panel is intentionally on loopback.
case "$HX_LISTEN_IP" in
    127.*) exit 0 ;;
esac

_lk="$HX_RUN/keendns-sync.lock"
if ! mkdir "$_lk" 2>/dev/null; then
    _ts=$(cat "$_lk/ts" 2>/dev/null || echo 0)
    case "$_ts" in ''|*[!0-9]*) _ts=0 ;; esac
    if [ $(( $(now_ts) - _ts )) -gt 120 ] 2>/dev/null; then
        rm -rf "$_lk" 2>/dev/null
        mkdir "$_lk" 2>/dev/null || exit 0
    else
        exit 0
    fi
fi
now_ts > "$_lk/ts" 2>/dev/null
trap 'rm -rf "$_lk" 2>/dev/null' EXIT INT TERM

NDMC="/bin/ndmc"
[ -x "$NDMC" ] || NDMC=$(command -v ndmc 2>/dev/null || true)
[ -n "$NDMC" ] && [ -x "$NDMC" ] || exit 0

_rci="http://localhost:79/rci/show/ip/http/proxy"
_px=$(curl -fsS --connect-timeout 2 --max-time 5 "$_rci" 2>/dev/null) || exit 0
printf '%s' "$_px" | jq -e 'type == "object"' >/dev/null 2>&1 || exit 0

_changed=0
_names=$(printf '%s' "$_px" | jq -r --arg p "$HX_LISTEN_PORT" '
    to_entries[]
    | select((.value.upstream // "") as $u
        | $u == ("127.0.0.1:" + $p)
          or $u == ("localhost:" + $p)
          or $u == ("[::1]:" + $p))
    | .key' 2>/dev/null)

for _name in $_names; do
    case "$_name" in
        ''|*[!A-Za-z0-9_-]*) continue ;;
    esac
    _old=$(printf '%s' "$_px" | jq -r --arg n "$_name" '.[$n].upstream // ""' 2>/dev/null)
    if "$NDMC" -c "ip http proxy $_name upstream http $HX_LISTEN_IP $HX_LISTEN_PORT" >/dev/null 2>&1; then
        _changed=1
        hx_log "keendns sync: proxy=$_name upstream=$_old -> $HX_LISTEN_IP:$HX_LISTEN_PORT"
    else
        hx_log "keendns sync: failed to update proxy=$_name upstream=$_old"
    fi
done

if [ "$_changed" = "1" ]; then
    "$NDMC" -c "system configuration save" >/dev/null 2>&1 \
        || hx_log "keendns sync: configuration save failed"
fi
exit 0
