#!/bin/sh
# hrenvpn-xray: ensure the native Keenetic "Proxy0" interface exists and is
# configured:
#
#   interface Proxy0
#       description Xray
#       security-level public
#       ip global <manual priority; default = WAN provider priority - 1>
#       proxy protocol socks5
#       proxy upstream 127.0.0.1 1182
#       up
#
# On first setup Proxy0 gets a priority one lower than the detected WAN
# interface (e.g. 699 for provider priority 700), so the provider stays the
# default connection by default. Any existing positive Proxy0 priority is
# kept as is: if the user makes Xray primary in Keenetic "Connection
# priorities", proxy0-setup.sh never resets it back to backup.
# The router graph uses "Xray / Proxy0" while Proxy0 carries traffic.
#
# Proxy0 is what makes the router graph show "Xray / Proxy0" instead of the
# provider uplink. The "proxy" NDMS component may be absent on a fresh router:
# in that case the script queues it once, commits the installation (the router
# reboots) and lets the next cron run create Proxy0.
#
# Bypass routes keep KeenDNS/NDNS cloud peers and WireGuard endpoints on the
# WAN uplink (also when Proxy0 is selected by a policy or becomes failover).
# Xray outbounds are bound to the WAN netdev so Xray's own traffic never loops.
#
# Safe to run from cron every minute: changes are applied only when needed.
set -u
umask 077

. /opt/etc/hrenvpn-xray/lib.sh
[ -r /opt/etc/hrenvpn-xray/panel.conf ] && . /opt/etc/hrenvpn-xray/panel.conf

PX_SOCKS_PORT=1182
PX_UPLINK_FILE="$HX_DIR/proxy0.uplink"
PX_READY_MARK="$HX_DIR/proxy0.ready"
PX_COMP_ATTEMPT="$HX_DIR/proxy0.component.attempt"
PX_WARN_TS="$HX_DIR/proxy0.warn.ts"
PX_BOUNCE_TS="$HX_DIR/proxy0.bounce.ts"
PX_XKEEN_EXCLUDE="/opt/etc/xkeen/ip_exclude.lst"
PX_XKEEN_HELPER="/opt/etc/xkeen/hx-exclude-print.sh"
PX_XKEEN_POLICY_DESC="XKeen"
PX_XKEEN_POLICY_BACKUP="$HX_BACKUPS/xkeen-policies.pre-policy.json"
PX_RCI="http://localhost:79/rci"
PX_NDNS_PEERS="31.135.14.238 178.250.154.58 95.213.212.50 185.162.93.70 87.228.71.67 5.35.2.42"
PX_COMPONENT_BACKOFF=21600
_px_excl_changed=0
_px_policy_changed=0
_px_xkeen_restarted=0

px_say() {
    hx_log "proxy0 setup: $*"
}

px_issue() { # log at most once per hour to keep cron quiet
    _now=$(now_ts)
    _last=$(cat "$PX_WARN_TS" 2>/dev/null || echo 0)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    if [ "$_last" -eq 0 ] || [ $((_now - _last)) -ge 3600 ]; then
        printf '%s\n' "$_now" > "$PX_WARN_TS" 2>/dev/null || true
        hx_log "proxy0 setup: $*"
    fi
}

px_rci() {
    curl -fsS --connect-timeout 2 --max-time 8 "$PX_RCI/$1" 2>/dev/null
}

px_rci_post() { # $1 = path (empty for root), $2 = JSON body
    curl -fsS --connect-timeout 2 --max-time 8 \
        -H 'Content-Type: application/json' -X POST \
        --data-binary "$2" "$PX_RCI/$1" 2>/dev/null
}

px_ndm() {
    hx_ndmc -c "$1" 2>&1
}

px_is_ipv4() {
    case "${1:-}" in ''|*[!0-9.]*|.*|*.|*..*) return 1 ;; esac
    _oldifs=$IFS
    IFS=.
    # shellcheck disable=SC2086
    set -- $1
    IFS=$_oldifs
    [ "$#" -eq 4 ] || return 1
    for _o in "$@"; do
        case "$_o" in ''|*[!0-9]*) return 1 ;; esac
        [ "${#_o}" -le 3 ] && [ "$_o" -le 255 ] || return 1
    done
    return 0
}

px_is_private_ipv4() { # rc 0 for ranges XKeen already excludes from redirect
    px_is_ipv4 "${1:-}" || return 0
    _oldifs=$IFS
    IFS=.
    # shellcheck disable=SC2086
    set -- $1
    IFS=$_oldifs
    case "$1" in
        0|10|127) return 0 ;;
        100) [ "$2" -ge 64 ] && [ "$2" -le 127 ] && return 0 ;;
        169) [ "$2" -eq 254 ] && return 0 ;;
        172) [ "$2" -ge 16 ] && [ "$2" -le 31 ] && return 0 ;;
        192) [ "$2" -eq 168 ] && return 0 ;;
    esac
    [ "$1" -ge 224 ] && return 0
    return 1
}

px_restart_xkeen() {
    [ -x "$HX_XKEEN_INIT" ] || return 0
    "$HX_XKEEN_INIT" restart >/dev/null 2>&1 || true
    _i=0
    while [ "$_i" -lt 12 ]; do
        pidof xray >/dev/null 2>&1 && break
        sleep 1
        _i=$((_i + 1))
    done
    if ! pidof xray >/dev/null 2>&1; then
        px_issue "Xray did not restart; Proxy0 setup deferred"
        return 1
    fi
    _px_xkeen_restarted=1
    return 0
}

px_add_exclude() { # $1 = IPv4 CIDR to exclude from XKeen Redirect
    _cidr="$1"
    grep -Fxq "$_cidr" "$PX_XKEEN_EXCLUDE" 2>/dev/null && return 0
    if [ -s "$PX_XKEEN_EXCLUDE" ] && [ -n "$(tail -c 1 "$PX_XKEEN_EXCLUDE" 2>/dev/null)" ]; then
        printf '\n' >> "$PX_XKEEN_EXCLUDE" 2>/dev/null || return 0
    fi
    printf '%s\n' "$_cidr" >> "$PX_XKEEN_EXCLUDE" 2>/dev/null || return 0
    _px_excl_changed=1
    px_say "XKeen exclude: $_cidr"
}

px_patch_xkeen_excludes() {
    _xi="$HX_XKEEN_INIT"
    [ -x "$_xi" ] || return 0
    # Older S99xkeen / XKeen already reads ip_exclude.lst natively.
    grep -Fq 'ip_exclude.lst' "$_xi" 2>/dev/null && return 0
    _hp="$PX_XKEEN_HELPER"
    _htmp="$HX_RUN/hx-exclude-print.$$"
    cat > "$_htmp" <<'HXHELPER'
#!/bin/sh
PATH=/opt/bin:/usr/sbin:/usr/bin:/sbin:/bin
f=/opt/etc/xkeen/ip_exclude.lst
[ -r "$f" ] || exit 0
sed 's/\r$//' "$f" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^#' | grep -v '^$' | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?' | tr '\n' ' '
exit 0
HXHELPER
    chmod 755 "$_htmp" 2>/dev/null || true
    if [ ! -f "$_hp" ] || ! cmp -s "$_htmp" "$_hp" 2>/dev/null; then
        if mv -f "$_htmp" "$_hp" 2>/dev/null; then
            chmod 755 "$_hp" 2>/dev/null || true
            _px_excl_changed=1
            grep -Fq 'hx-exclude-print.sh' "$_xi" 2>/dev/null && px_say "XKeen exclude helper updated"
        else
            rm -f "$_htmp" 2>/dev/null
            px_issue "cannot install XKeen exclude helper"
            return 0
        fi
    else
        rm -f "$_htmp" 2>/dev/null
    fi
    grep -Fq 'hx-exclude-print.sh' "$_xi" 2>/dev/null && return 0
    grep -Fq 'get_exclude_ip4()' "$_xi" 2>/dev/null || return 0

    if [ ! -f "$HX_BACKUPS/xkeen-init.pre-user-excludes" ]; then
        cp -p "$_xi" "$HX_BACKUPS/xkeen-init.pre-user-excludes" 2>/dev/null || true
        chmod 600 "$HX_BACKUPS/xkeen-init.pre-user-excludes" 2>/dev/null || true
    fi
    _xtmp="$HX_RUN/xkeen-init.$$"
    awk '
        /^get_exclude_ip4\(\)/ { infn = 1 }
        infn && !done && /ipv4_my=/ {
            indent = $0
            sub(/[^[:blank:]].*$/, "", indent)
            print indent "# hrenvpn-user-excludes"
            print indent "ipv4_user=\"\""
            print indent "[ -x /opt/etc/xkeen/hx-exclude-print.sh ] && ipv4_user=$(/opt/etc/xkeen/hx-exclude-print.sh)"
            print indent "ipv4_my=$(echo \"${ipv4_eth}${ipv4_exclude}${ipv4_user}\" | tr -s \" \")"
            done = 1
            next
        }
        { print }
    ' "$_xi" > "$_xtmp" 2>/dev/null || { rm -f "$_xtmp" 2>/dev/null; px_issue "cannot patch XKeen init for user excludes"; return 0; }
    if ! grep -Fq 'hx-exclude-print.sh' "$_xtmp" 2>/dev/null || ! sh -n "$_xtmp" >/dev/null 2>&1; then
        rm -f "$_xtmp" 2>/dev/null
        px_issue "XKeen init patch failed syntax check; left unchanged"
        return 0
    fi
    chmod 755 "$_xtmp" 2>/dev/null || true
    if mv -f "$_xtmp" "$_xi" 2>/dev/null; then
        chmod 755 "$_xi" 2>/dev/null || true
        _px_excl_changed=1
        px_say "XKeen init patched to honor ip_exclude.lst"
    else
        rm -f "$_xtmp" 2>/dev/null
        px_issue "cannot install patched XKeen init"
    fi
    return 0
}

# XKeen Redirect intercepts every TCP packet in nat PREROUTING except private
# ranges and the WAN address. A WireGuard tunnel address in public IP space
# (for example 11.8.1.6/32 or 11.8.1.7/32) would be redirected to Xray too,
# cutting off management access to the router over that tunnel. Exclude all
# non-private WireGuard addresses and their /24 tunnel subnet.
px_sync_xkeen_excludes() {
    [ -d /opt/etc/xkeen ] || return 0
    if [ ! -f "$PX_XKEEN_EXCLUDE" ]; then
        : > "$PX_XKEEN_EXCLUDE" 2>/dev/null || return 0
        chmod 644 "$PX_XKEEN_EXCLUDE" 2>/dev/null || true
    fi
    _wg_ips=$(printf '%s' "$_ifs" | jq -r 'to_entries[]? | select((.value.type // "") == "Wireguard") | (.value.address // "")' 2>/dev/null)
    for _wip in $_wg_ips; do
        px_is_ipv4 "$_wip" || continue
        px_is_private_ipv4 "$_wip" && continue
        px_add_exclude "$_wip/32"
        _oldifs=$IFS
        IFS=.
        # shellcheck disable=SC2086
        set -- $_wip
        IFS=$_oldifs
        px_add_exclude "$1.$2.$3.0/24"
    done
    # Modern XKeen S24xray does not read ip_exclude.lst by itself; add support.
    px_patch_xkeen_excludes
}

# XKeen Redirect scopes its nat PREROUTING jump by the connmark of a Keenetic
# policy whose description is "xkeen" (case-insensitive). Without that policy
# XKeen redirects every LAN TCP connection to Xray, bypassing the provider's
# direct routing and Keenetic dns-proxy domain routes through Proxy0/WireGuard.
# Create an unassigned policy with description "XKeen" when none exists; the
# policy has no permitted interfaces and no hosts, so normal LAN/TV traffic
# stays direct while domains explicitly routed in Keenetic go to their profile.
px_ensure_xkeen_policy() {
    [ -d /opt/etc/xkeen ] || return 0
    [ -x "$HX_XKEEN_INIT" ] || return 0
    _pols=$(px_rci show/ip/policy)
    [ -n "$_pols" ] || { px_issue "cannot read Keenetic policies; XKeen scoping policy deferred"; return 0; }
    if printf '%s' "$_pols" | jq -e 'to_entries[]? | select(((.value.description // "") | ascii_downcase) == "xkeen")' >/dev/null 2>&1; then
        return 0
    fi
    _name=""
    _i=1
    while [ "$_i" -le 32 ]; do
        if ! printf '%s' "$_pols" | jq -e --arg n "Policy$_i" 'has($n)' >/dev/null 2>&1; then
            _name="Policy$_i"
            break
        fi
        _i=$((_i + 1))
    done
    [ -n "$_name" ] || { px_issue "cannot find a free NDMS policy name for XKeen"; return 0; }
    if [ ! -f "$PX_XKEEN_POLICY_BACKUP" ]; then
        mkdir -p "${PX_XKEEN_POLICY_BACKUP%/*}" 2>/dev/null || true
        printf '%s\n' "$_pols" > "$PX_XKEEN_POLICY_BACKUP" 2>/dev/null || true
        chmod 600 "$PX_XKEEN_POLICY_BACKUP" 2>/dev/null || true
    fi
    _payload=$(jq -cn --arg n "$_name" --arg d "$PX_XKEEN_POLICY_DESC" '{ip:{policy:{($n):{description:$d}}}}' 2>/dev/null)
    [ -n "$_payload" ] || { px_issue "cannot build XKeen policy request"; return 0; }
    _resp=$(px_rci_post "" "$_payload") || _resp=""
    _pols2=$(px_rci show/ip/policy)
    if ! printf '%s' "$_pols2" | jq -e 'to_entries[]? | select(((.value.description // "") | ascii_downcase) == "xkeen")' >/dev/null 2>&1; then
        px_issue "cannot create Keenetic policy '$_name' (XKeen): $(printf '%s' "$_resp" | tr '\r\n' '  ' | cut -c1-140)"
        return 0
    fi
    _sresp=$(px_rci_post "" '{"system":{"configuration":{"save":true}}}') || _sresp=""
    [ -n "$_sresp" ] || px_issue "XKeen policy created but configuration save failed"
    _px_policy_changed=1
    px_say "created Keenetic policy $_name (description $PX_XKEEN_POLICY_DESC) to scope XKeen Redirect"
    return 0
}

# Serialize with cron/install runs. A stale lock is dropped after 5 min.
_lk="$HX_RUN/proxy0-setup.lock"
if ! mkdir "$_lk" 2>/dev/null; then
    _ts=$(cat "$_lk/ts" 2>/dev/null || echo 0)
    case "$_ts" in ''|*[!0-9]*) _ts=0 ;; esac
    if [ $(( $(now_ts) - _ts )) -gt 300 ] 2>/dev/null; then
        rm -rf "$_lk" 2>/dev/null
        mkdir "$_lk" 2>/dev/null || exit 0
    else
        exit 0
    fi
fi
now_ts > "$_lk/ts" 2>/dev/null

_tmp_rc="$HX_RUN/proxy0-running.$$"
_tmp_out="$HX_RUN/proxy0-out.$$"
_tmp_dir="$HX_RUN/proxy0-test.$$"
px_cleanup() {
    rm -rf "$_lk" "$_tmp_dir" 2>/dev/null
    rm -f "$_tmp_rc" "$_tmp_out" "$_tmp_out.bak" 2>/dev/null
}
trap px_cleanup EXIT INT TERM

_ver=$(px_rci show/version)
_ifs=$(px_rci show/interface)
[ -n "$_ifs" ] || exit 0

_exists=false
if printf '%s' "$_ifs" | jq -e 'has("Proxy0")' >/dev/null 2>&1; then
    _exists=true
fi

# ---------------------------------------------------------------- proxy component
if [ "$_exists" != "true" ]; then
    [ -n "$_ver" ] || exit 0
    _has_proxy=$(printf '%s' "$_ver" | jq -r '(((.ndw.components // "") | split(",")) | index("proxy")) != null' 2>/dev/null)
    if [ "$_has_proxy" != "true" ]; then
        _now=$(now_ts)
        _last=0
        [ -f "$PX_COMP_ATTEMPT" ] && _last=$(cat "$PX_COMP_ATTEMPT" 2>/dev/null || echo 0)
        case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
        if [ "$_last" -gt 0 ] && [ $((_now - _last)) -lt "$PX_COMPONENT_BACKOFF" ]; then
            exit 0
        fi
        printf '%s\n' "$_now" > "$PX_COMP_ATTEMPT" 2>/dev/null || true
        _out=$(px_ndm "components install proxy")
        _rc=$?
        _ok=0
        case "$_out" in *queued*|*installed*|*'already'*) _ok=1 ;; esac
        if [ "$_rc" != "0" ] || [ "$_ok" != "1" ]; then
            px_say "cannot queue proxy component (rc=$_rc): $(printf '%s' "$_out" | tr '\r\n' '  ' | cut -c1-160)"
            exit 0
        fi
        hx_ndmc -c "system configuration save" >/dev/null 2>&1 || true
        # `ndmc -c "components commit"` is a continue-command and gets cancelled
        # when the one-shot CLI exits. Use the local RCI HTTP endpoint instead:
        # it starts the update task and lets the router reboot after download.
        _cout=$(px_rci_post "components/commit" '{}' 2>/dev/null) || _cout=""
        if [ -n "$_cout" ]; then
            _crc=0
        else
            _cout=$(px_ndm "components commit" 2>&1)
            _crc=$?
        fi
        if [ "$_crc" != "0" ] || [ -z "$_cout" ]; then
            px_say "components commit failed (rc=$_crc): $(printf '%s' "$_cout" | tr '\r\n' '  ' | cut -c1-120)"
            exit 0
        fi
        px_say "proxy component queued; installation committed (router will reboot)"
        exit 0
    fi
    rm -f "$PX_COMP_ATTEMPT" 2>/dev/null || true
fi

# Proxy0 forwards to Xray's local SOCKS inbound; do not create it while Xray is down.
if ! pidof xray >/dev/null 2>&1; then
    px_issue "Xray is not running; Proxy0 setup deferred"
    exit 0
fi

if ! hx_ndmc -c "show running-config" > "$_tmp_rc" 2>/dev/null || [ ! -s "$_tmp_rc" ]; then
    px_issue "cannot read running-config"
    exit 0
fi

# ---------------------------------------------------------------- WAN uplink detection
px_detect_uplink() {
    _px_ndms=""
    _px_net=""
    if [ -s "$PX_UPLINK_FILE" ]; then
        read -r _px_sn _px_snet < "$PX_UPLINK_FILE" 2>/dev/null || true
        case "$_px_sn" in
            ''|*[!A-Za-z0-9._/-]*) ;;
            *)
                if printf '%s' "$_ifs" | jq -e --arg n "$_px_sn" 'has($n)' >/dev/null 2>&1 \
                    && [ -n "${_px_snet:-}" ] && [ -d "/sys/class/net/$_px_snet" ]; then
                    printf '%s %s' "$_px_sn" "$_px_snet"
                    return 0
                fi
                ;;
        esac
    fi

    _px_routes=$(px_rci show/ip/route)
    if [ -n "$_px_routes" ]; then
        _px_ndms=$(printf '%s' "$_px_routes" | jq -r \
            '[.[]? | select(.destination == "0.0.0.0/0" and .interface != "Proxy0") | .interface][0] // ""' 2>/dev/null)
    fi
    if [ -z "$_px_ndms" ] && [ "$_exists" = "true" ]; then
        _px_ndms=$(printf '%s' "$_ifs" | jq -r '.Proxy0.via // ""' 2>/dev/null)
    fi
    case "$_px_ndms" in
        ''|Proxy0|*[!A-Za-z0-9._/-]*) return 1 ;;
    esac
    printf '%s' "$_ifs" | jq -e --arg n "$_px_ndms" 'has($n)' >/dev/null 2>&1 || return 1

    # Prefer matching the NDMS interface IPv4 to the kernel netdev; this also
    # works when Proxy0 already owns the default route.
    _px_addr=$(printf '%s' "$_ifs" | jq -r --arg n "$_px_ndms" '.[$n].address // ""' 2>/dev/null)
    if [ -n "$_px_addr" ]; then
        _px_net=$(ip -o -4 addr show 2>/dev/null | awk -v a="$_px_addr" '{
            for (i = 1; i <= NF; i++) if ($i == "inet") {
                split($(i + 1), p, "/");
                if (p[1] == a) { gsub(":", "", $2); print $2; exit }
            }
        }')
    fi
    if [ -z "$_px_net" ]; then
        _px_net=$(ip route show default 2>/dev/null | awk '{
            for (i = 1; i <= NF; i++) if ($i == "dev") {
                d = $(i + 1);
                if (d !~ /^t2s/ && d != "lo") { print d; exit }
            }
        }')
    fi
    case "$_px_net" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
    [ -d "/sys/class/net/$_px_net" ] || return 1
    printf '%s %s' "$_px_ndms" "$_px_net"
}

_pair=$(px_detect_uplink 2>/dev/null) || _pair=""
if [ -z "$_pair" ]; then
    px_issue "cannot determine WAN uplink; Proxy0 setup deferred"
    exit 0
fi
# shellcheck disable=SC2086
set -- $_pair
_ndms="$1"
_netdev="$2"
case "$_ndms" in ''|Proxy0|*[!A-Za-z0-9._/-]*) exit 0 ;; esac
case "$_netdev" in ''|*[!A-Za-z0-9._-]*) exit 0 ;; esac
[ -d "/sys/class/net/$_netdev" ] || exit 0

if [ "$(cat "$PX_UPLINK_FILE" 2>/dev/null)" != "$_ndms $_netdev" ]; then
    printf '%s %s\n' "$_ndms" "$_netdev" > "$PX_UPLINK_FILE" 2>/dev/null || true
    chmod 600 "$PX_UPLINK_FILE" 2>/dev/null || true
    px_say "WAN uplink: $_ndms ($_netdev)"
fi

# Proxy0 gets the provider priority - 1 only when it has no priority yet.
# Any existing positive priority is preserved: the user may deliberately set
# Proxy0 (Xray) primary in Keenetic "Connection priorities" and the cron script
# must not reset it to backup on the next minute.
_provider_prio=$(printf '%s' "$_ifs" | jq -r --arg n "$_ndms" '.[$n].priority // 0' 2>/dev/null)
case "$_provider_prio" in ''|*[!0-9]*) _provider_prio=0 ;; esac
_px_priority=""
if [ "$_provider_prio" -gt 1 ]; then
    _px_priority=$((_provider_prio - 1))
    [ "$_px_priority" -gt 65534 ] && _px_priority=65534
fi

# Keep the panel's Xray uplink and outbounds on a real WAN netdev.
# An explicit choice made in the panel (POST /uplink sets uplink_manual=true)
# is respected even when WAN detection points to another interface: otherwise
# proxy0-setup would revert, for example, a manual ppp0 selection back to nwg1
# every minute. Only auto mode (uplink_iface empty, uplink_manual=false) or an
# invalid/manual value pointing to Proxy0's own netdev follows detected WAN.
_px_iface_net=""
_px_iface_addr=$(printf '%s' "$_ifs" | jq -r '.Proxy0.address // ""' 2>/dev/null)
if [ -n "$_px_iface_addr" ]; then
    _px_iface_net=$(ip -o -4 addr show 2>/dev/null | awk -v a="$_px_iface_addr" '{
        for (i = 1; i <= NF; i++) if ($i == "inet") {
            split($(i + 1), p, "/");
            if (p[1] == a) { gsub(":", "", $2); print $2; exit }
        }
    }')
fi
_bind_netdev="$_netdev"
if [ -f "$HX_STATE" ]; then
    _cur=$(jq -r '.uplink_iface // ""' "$HX_STATE" 2>/dev/null)
    _manual=$(jq -r 'if .uplink_manual == true then "true" else "false" end' "$HX_STATE" 2>/dev/null)
    case "$_cur" in
        ''|lo|*[!A-Za-z0-9._-]*) _cur_ok=0 ;;
        *) [ -d "/sys/class/net/$_cur" ] && _cur_ok=1 || _cur_ok=0 ;;
    esac
    if [ "$_manual" = "true" ] && [ "$_cur_ok" = "1" ] && [ "$_cur" != "$_px_iface_net" ]; then
        _bind_netdev="$_cur"
    else
        # Auto mode (or an invalid manual choice): follow the detected WAN netdev.
        if [ "$_cur" != "$_netdev" ] || [ "$_manual" = "true" ]; then
            if jq --arg i "$_netdev" '.uplink_iface = $i | .uplink_manual = false | .updated = (now | floor)' \
                "$HX_STATE" > "$_tmp_out" 2>/dev/null && [ -s "$_tmp_out" ]; then
                if chmod 600 "$_tmp_out" 2>/dev/null && mv -f "$_tmp_out" "$HX_STATE" 2>/dev/null; then
                    px_say "panel uplink iface set to '$_netdev' (was '${_cur:-empty}')"
                else
                    rm -f "$_tmp_out" 2>/dev/null
                    px_issue "cannot replace state.json with updated uplink iface"
                fi
            else
                rm -f "$_tmp_out" 2>/dev/null
                px_issue "cannot update state.json uplink iface"
            fi
        fi
    fi
fi

# Bind Xray outbounds to the binding netdev before Proxy0 takes the default route.
# Otherwise Xray's own dials would follow the default route into Proxy0 -> loop.
# The caller passes either the manually selected uplink or the detected WAN netdev.
px_bind_outbounds() {
    _bind="${1:-}"
    case "$_bind" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
    [ -d "/sys/class/net/$_bind" ] || return 0
    [ -f "$HX_OUTBOUNDS" ] || return 0
    jq --arg i "$_bind" '
        if (.outbounds | type) != "array" then . else
            .outbounds |= map(
                if (type == "object")
                    and ((.protocol // "") as $p | ($p != "" and $p != "blackhole" and $p != "dns")) then
                    . as $o |
                    (($o.streamSettings // {}) | if type == "object" then . else {} end) as $ss |
                    (($ss.sockopt // {}) | if type == "object" then . else {} end) as $so |
                    $o + {streamSettings: ($ss + {sockopt: ($so + {interface: $i})})}
                else . end
            )
        end
    ' "$HX_OUTBOUNDS" > "$_tmp_out" 2>/dev/null || {
        rm -f "$_tmp_out" 2>/dev/null
        px_issue "cannot process Xray outbounds"
        return 1
    }
    [ -s "$_tmp_out" ] || {
        rm -f "$_tmp_out" 2>/dev/null
        px_issue "cannot process Xray outbounds"
        return 1
    }
    if cmp -s "$_tmp_out" "$HX_OUTBOUNDS" 2>/dev/null; then
        rm -f "$_tmp_out" 2>/dev/null
        return 0
    fi
    cp -p "$HX_OUTBOUNDS" "$_tmp_out.bak" 2>/dev/null || true

    # Test the candidate with the real Xray binary before replacing anything.
    rm -rf "$_tmp_dir" 2>/dev/null
    mkdir -p "$_tmp_dir" 2>/dev/null || { rm -f "$_tmp_out" "$_tmp_out.bak" 2>/dev/null; return 1; }
    cp "$HX_XRAY_CFG"/*.json "$_tmp_dir/" 2>/dev/null || true
    cp "$_tmp_out" "$_tmp_dir/04_outbounds.json" 2>/dev/null || { rm -rf "$_tmp_dir"; return 1; }
    if ! "$HX_XRAY_BIN" run -test -confdir "$_tmp_dir" >/dev/null 2>&1; then
        px_issue "Xray config test failed after binding outbounds to $_bind; left unchanged"
        rm -rf "$_tmp_dir" 2>/dev/null
        rm -f "$_tmp_out" "$_tmp_out.bak" 2>/dev/null
        return 1
    fi
    rm -rf "$_tmp_dir" 2>/dev/null

    if [ ! -f "$HX_BACKUPS/04_outbounds.pre-proxy0.json" ] && [ -f "$_tmp_out.bak" ]; then
        cp -p "$_tmp_out.bak" "$HX_BACKUPS/04_outbounds.pre-proxy0.json" 2>/dev/null || true
        chmod 600 "$HX_BACKUPS/04_outbounds.pre-proxy0.json" 2>/dev/null || true
    fi
    rm -f "$_tmp_out.bak" 2>/dev/null
    chmod 644 "$_tmp_out" 2>/dev/null || true
    if ! mv -f "$_tmp_out" "$HX_OUTBOUNDS" 2>/dev/null; then
        rm -f "$_tmp_out" 2>/dev/null
        px_issue "cannot install updated outbounds"
        return 1
    fi
    if ! px_restart_xkeen; then
        return 1
    fi
    px_say "Xray outbounds bound to netdev $_bind"
    return 0
}

# Write XKeen excludes and policy first: the outbounds restart below will load them too.
px_sync_xkeen_excludes
px_ensure_xkeen_policy
px_bind_outbounds "$_bind_netdev" || exit 0
if [ "$_px_excl_changed" = "1" ] || [ "$_px_policy_changed" = "1" ]; then
    if [ "$_px_xkeen_restarted" != "1" ]; then
        px_restart_xkeen || exit 0
        [ "$_px_excl_changed" = "1" ] && px_say "XKeen firewall reloaded with WireGuard excludes"
        [ "$_px_policy_changed" = "1" ] && px_say "XKeen firewall reloaded with policy-scoped Redirect"
    fi
fi

# ---------------------------------------------------------------- bypass routes
_targets=" "
_add_target() {
    px_is_ipv4 "${1:-}" || return 0
    case "$_targets" in *" $1 "*) return 0 ;; esac
    _targets="${_targets}$1 "
}
for _ip in $PX_NDNS_PEERS; do _add_target "$_ip"; done

_nd=$(px_rci show/ndns)
if [ -n "$_nd" ]; then
    for _ip in $(printf '%s' "$_nd" | jq -r '(.ttp.tunnel // [])[]? | (.["target-remote"] // "") | split(":")[0]' 2>/dev/null); do
        _add_target "$_ip"
    done
fi

# Endpoints of all WireGuard interfaces must stay on the physical uplink too.
for _ip in $(awk '
    /^interface Wireguard[^ ]*$/ { on = 1; next }
    on && /^!/ { on = 0 }
    on && $1 == "endpoint" { ep = $2; sub(/:.*/, "", ep); print ep }
' "$_tmp_rc" 2>/dev/null); do
    _add_target "$_ip"
done

_routes_changed=0
for _ip in $_targets; do
    if grep -Eq "^[[:space:]]*ip route ${_ip}([[:space:]]|$)" "$_tmp_rc" 2>/dev/null; then
        continue
    fi
    _out=$(px_ndm "ip route $_ip $_ndms")
    _rc=$?
    if [ "$_rc" = "0" ]; then
        _routes_changed=1
        px_say "bypass route $_ip -> $_ndms"
    else
        px_issue "cannot add bypass route $_ip -> $_ndms: $(printf '%s' "$_out" | tr '\r\n' '  ' | cut -c1-120)"
    fi
done

_need_presave=0
[ "$_routes_changed" = "1" ] && _need_presave=1
[ ! -f "$PX_READY_MARK" ] && _need_presave=1
if [ "$_need_presave" = "1" ]; then
    if ! hx_ndmc -c "system configuration save" >/dev/null 2>&1; then
        px_issue "configuration save failed before Proxy0 activation"
        exit 0
    fi
fi

# ---------------------------------------------------------------- Proxy0 interface
_px_block=$(awk '/^interface Proxy0$/{f=1} f{print} f&&/^!$/{exit}' "$_tmp_rc" 2>/dev/null)
px_have_line() {
    printf '%s\n' "$_px_block" | awk '{$1 = $1; print}' | grep -Fxq "$1" 2>/dev/null
}

_px_changed=0
_px_failed=0
if [ "$_exists" != "true" ]; then
    _out=$(px_ndm "interface Proxy0")
    _rc=$?
    _i=0
    while [ "$_i" -lt 3 ]; do
        _ifs=$(px_rci show/interface)
        if printf '%s' "$_ifs" | jq -e 'has("Proxy0")' >/dev/null 2>&1; then
            _exists=true
            break
        fi
        sleep 1
        _i=$((_i + 1))
    done
    if [ "$_exists" != "true" ]; then
        px_issue "cannot create Proxy0 interface (rc=$_rc): $(printf '%s' "$_out" | tr '\r\n' '  ' | cut -c1-140)"
        exit 0
    fi
    _px_block=""
    _px_changed=1
    px_say "created interface Proxy0"
fi

px_apply() { # $1 = full CLI command
    _out=$(px_ndm "$1")
    _rc=$?
    if [ "$_rc" != "0" ]; then
        px_issue "command failed (rc=$_rc): $1: $(printf '%s' "$_out" | tr '\r\n' '  ' | cut -c1-120)"
        return 1
    fi
    _px_changed=1
    return 0
}

if ! px_have_line "description Xray"; then
    px_apply "interface Proxy0 description Xray" || _px_failed=1
    _px_block="$_px_block
    description Xray"
fi
if [ "$_px_failed" = "0" ] && ! px_have_line "security-level public"; then
    px_apply "interface Proxy0 security-level public" || _px_failed=1
    _px_block="$_px_block
    security-level public"
fi
_px_effective_prio=""
if [ "$_px_failed" = "0" ]; then
    _px_cur_prio=$(printf '%s\n' "$_px_block" | awk '$1 == "ip" && $2 == "global" { print $3; exit }')
    case "$_px_cur_prio" in ''|*[!0-9]*) _px_cur_prio="" ;; esac
    if [ -n "$_px_priority" ]; then
        if [ -n "$_px_cur_prio" ] && [ "$_px_cur_prio" -ge 1 ]; then
            # Respect any manual priority, including Xray selected as primary.
            _px_effective_prio="$_px_cur_prio"
        else
            px_apply "interface Proxy0 ip global $_px_priority" || _px_failed=1
            _px_block="$_px_block
    ip global $_px_priority"
            _px_effective_prio="$_px_priority"
        fi
    else
        if [ -n "$_px_cur_prio" ]; then
            px_apply "interface Proxy0 no ip global" || _px_failed=1
            _px_block="$_px_block
    no ip global"
        fi
        _px_effective_prio="none"
    fi
fi
if [ "$_px_failed" = "0" ] && ! px_have_line "proxy protocol socks5"; then
    px_apply "interface Proxy0 proxy protocol socks5" || _px_failed=1
    _px_block="$_px_block
    proxy protocol socks5"
fi
if [ "$_px_failed" = "0" ] && ! px_have_line "proxy upstream 127.0.0.1 $PX_SOCKS_PORT"; then
    px_apply "interface Proxy0 proxy upstream 127.0.0.1 $PX_SOCKS_PORT" || _px_failed=1
    _px_block="$_px_block
    proxy upstream 127.0.0.1 $PX_SOCKS_PORT"
fi
if [ "$_px_failed" != "0" ]; then
    exit 0
fi
if ! px_have_line "up"; then
    if ! px_apply "interface Proxy0 up"; then
        exit 0
    fi
    _px_changed=1
fi

# Save the new Proxy0 configuration; persist marker only after a successful save.
if [ "$_px_changed" = "1" ] || [ ! -f "$PX_READY_MARK" ]; then
    if hx_ndmc -c "system configuration save" >/dev/null 2>&1; then
        printf '%s\n' 'v1' > "$PX_READY_MARK" 2>/dev/null || true
        chmod 600 "$PX_READY_MARK" 2>/dev/null || true
        if [ "$_px_changed" = "1" ]; then
            px_say "Proxy0 configured (socks5 127.0.0.1:$PX_SOCKS_PORT, priority ${_px_effective_prio:-none}; provider $_ndms priority $_provider_prio; manual priority is preserved)"
        fi
    else
        px_issue "configuration save failed after Proxy0 update"
        exit 0
    fi
fi

# ---------------------------------------------------------------- runtime check / NDMS 5.2 IPv4 fix
px_px_state() {
    _px_all=$(px_rci show/interface)
    _pxj=$(printf '%s' "$_px_all" | jq -c '.Proxy0 // {}' 2>/dev/null)
    [ -n "$_pxj" ] || _pxj='{}'
    _pstate=$(printf '%s' "$_pxj" | jq -r '.state // ""' 2>/dev/null)
    _player4=$(printf '%s' "$_pxj" | jq -r '.summary.layer.ipv4 // ""' 2>/dev/null)
    _pdefault=$(printf '%s' "$_pxj" | jq -r '.defaultgw // false' 2>/dev/null)
    _plink=$(printf '%s' "$_pxj" | jq -r '.link // ""' 2>/dev/null)
    _prov_default=$(printf '%s' "$_px_all" | jq -r --arg n "$_ndms" '.[$n].defaultgw // false' 2>/dev/null)
}

px_px_state
if [ "$_px_changed" = "1" ] && [ "$_pstate" != "up" ]; then
    _i=0
    while [ "$_i" -lt 8 ]; do
        sleep 1
        px_px_state
        [ "$_pstate" = "up" ] && break
        _i=$((_i + 1))
    done
fi

# NDMS 5.2 bug: after a proxy flap Proxy0 can stay link-up/connected while its
# IPv4 layer remains disabled. Bounce it and drop the stale 172.20.12.1/32 from
# the tunnel netdev, as on the reference router.
if [ "$_pstate" = "up" ] && [ "$_player4" != "running" ]; then
    _now=$(now_ts)
    _lastb=$(cat "$PX_BOUNCE_TS" 2>/dev/null || echo 0)
    case "$_lastb" in ''|*[!0-9]*) _lastb=0 ;; esac
    if [ $((_now - _lastb)) -ge 300 ]; then
        printf '%s\n' "$_now" > "$PX_BOUNCE_TS" 2>/dev/null || true
        px_say "restoring Proxy0 IPv4 layer (NDMS 5.2 workaround)"
        px_ndm "interface Proxy0 down" >/dev/null 2>&1 || true
        sleep 2
        _tdev=$(ip -o -4 addr show 2>/dev/null | awk '/172[.]20[.]12[.]1\// { gsub(":", "", $2); print $2; exit }')
        if [ -n "$_tdev" ]; then
            ip addr del 172.20.12.1/32 dev "$_tdev" >/dev/null 2>&1 || true
        fi
        px_ndm "interface Proxy0 up" >/dev/null 2>&1 || true
        _i=0
        while [ "$_i" -lt 10 ]; do
            sleep 1
            px_px_state
            [ "$_pstate" = "up" ] && [ "$_player4" = "running" ] && break
            _i=$((_i + 1))
        done
    fi
fi

if [ "$_pstate" != "up" ] || [ "$_player4" != "running" ]; then
    px_issue "Proxy0 is not ready (state=${_pstate:-?}, link=${_plink:-?}, ipv4=${_player4:-?}, default=${_pdefault:-?})"
else
    rm -f "$PX_WARN_TS" 2>/dev/null || true
fi
exit 0
