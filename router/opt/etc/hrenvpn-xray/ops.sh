#!/bin/sh
# hrenvpn-xray: Xray config generation, validation, apply, probe, ping.
# Sourced by api.sh after lib.sh.

# ---------------------------------------------------------------- outbound builder

hx_uplink_iface() { # echoes configured uplink netdev (validated) or empty
    _if=$(jq -r '.uplink_iface // ""' "$HX_STATE" 2>/dev/null)
    case "$_if" in
        ''|lo|*[!A-Za-z0-9._-]*) _if="" ;;
        *) [ -d "/sys/class/net/$_if" ] || _if="" ;;
    esac
    if [ -z "$_if" ] && [ -r "$HX_DIR/proxy0.uplink" ]; then
        read -r _u1 _u2 _urest < "$HX_DIR/proxy0.uplink" 2>/dev/null || true
        case "${_u2:-}" in
            ''|lo|*[!A-Za-z0-9._-]*) ;;
            *) [ -d "/sys/class/net/$_u2" ] && _if="$_u2" ;;
        esac
    fi
    printf '%s' "$_if"
}

# Real router interfaces for the uplink selector: all /sys/class/net entries
# except loopback, enriched with NDMS metadata from the local RCI (description,
# type, IPv4, state, default gateway) for human-friendly labels. Always returns
# a JSON array; when RCI is unavailable it falls back to bare netdev names.
hx_uplink_interfaces_json() {
    _hu_cur=$(hx_uplink_iface)
    _hu_nets=""
    for _hu_p in /sys/class/net/*; do
        [ -e "$_hu_p" ] || continue
        _hu_n=${_hu_p##*/}
        [ "$_hu_n" = "lo" ] && continue
        case "$_hu_n" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
        _hu_nets="${_hu_nets}${_hu_nets:+ }$_hu_n"
    done

    _hu_tsv=""
    if [ -n "$_hu_nets" ]; then
        _hu_tsv=$(ip -o -4 addr show 2>/dev/null | awk -v dir="/sys/class/net" -v want="$_hu_nets" '
            BEGIN {
                n = split(want, a, " ")
                for (i = 1; i <= n; i++) { order[i] = a[i]; wanted[a[i]] = 1 }
            }
            {
                dev = $2; sub(/:$/, "", dev)
                if (!(dev in wanted) || (dev in ipmap)) next
                for (i = 1; i <= NF; i++) if ($i == "inet") {
                    ip = $(i + 1); sub(/\/.*/, "", ip); break
                }
                if (ip != "") ipmap[dev] = ip
            }
            END {
                for (i = 1; i <= n; i++) {
                    nm = order[i]
                    op = ""; f = dir "/" nm "/operstate"
                    if ((getline op < f) > 0) { } else op = ""
                    close(f)
                    car = ""; f = dir "/" nm "/carrier"
                    if ((getline car < f) > 0) { } else car = ""
                    close(f)
                    st = "down"
                    if (op == "up" || (op == "unknown" && car == "1")) st = "up"
                    printf "%s\t%s\t%s\n", nm, st, ((nm in ipmap) ? ipmap[nm] : "")
                }
            }
        ')
    fi

    _hu_defs=$(ip -o route show default 2>/dev/null | awk '{
        for (i = 1; i <= NF; i++) if ($i == "dev") {
            d = $(i + 1)
            if (!(d in seen)) { seen[d] = 1; printf "%s ", d }
            break
        }
    }')

    _hu_rci=$(curl -fsS --connect-timeout 1 --max-time 3 "http://localhost:79/rci/show/interface" 2>/dev/null) || _hu_rci=""

    _hu_filter='
        (if type == "object" then . else {} end) as $r |
        ($tsv | split("\n") | map(select(length > 0) | split("\t") | {
            name: .[0], state: (.[1] // ""), ipv4: (.[2] // "")
        })) as $nets |
        ($nets | map(.name)) as $names |
        ($defdevs | split(" ") | map(select(length > 0))) as $defs |

        def guess_type($id):
            ($id | sub("[0-9]+$"; "")) as $t |
            if ($t | length) > 0 then $t else $id end;

        def ndms_match($id; $v; $names; $nets):
            ($v.address // "") as $addr |
            ($id | ascii_downcase) as $idl |
            (
                (if ($names | index($id)) != null then [{n: $id, why: "id"}] else [] end) +
                (if (($addr | type) == "string") and ($addr != "") then
                    [$nets[] | select(.ipv4 == $addr) | {n: .name, why: "ip"}]
                 else [] end) +
                (if ($idl | test("^wireguard[0-9]+$")) then
                    [("nwg" + ($idl | sub("^wireguard"; ""))) | {n: ., why: "pattern"}]
                 elif ($idl | test("^(usblte|usbqmi|usbmodem)[0-9]+$")) then
                    [("lte_br" + ($idl | sub("^(usblte|usbqmi|usbmodem)"; ""))) | {n: ., why: "pattern"}]
                 elif ($idl | test("^pppoe[0-9]+$")) then
                    [("ppp" + ($idl | sub("^pppoe"; ""))) | {n: ., why: "pattern"}]
                 else [] end)
            ) as $raw |
            [ $raw[] | .n as $n | select(($names | index($n)) != null) |
              {n: $n, why: .why, score: (
                  (if (($v.defaultgw // false) == true) then 100 else 0 end) +
                  (if .why == "ip" then 20 elif .why == "id" then 15 else 10 end) +
                  (if (($v.state // "") == "up") then 5 else 0 end) +
                  (if (($v.priority // null) | type) == "number" then 1 else 0 end)
              )} ] |
            if length > 0 then max_by(.score) else null end;

        (
            [
                $r | to_entries[] |
                . as $e |
                (if ($e.value | type) == "object" then $e.value else {} end) as $v |
                ndms_match($e.key; $v; $names; $nets) as $m |
                select($m != null) |
                {
                    net: $m.n,
                    score: $m.score,
                    id: $e.key,
                    description: (($v.description // "") | tostring),
                    type: ((($v.type // "") | tostring) as $t |
                        if $t != "" then $t else guess_type($e.key) end),
                    ndms_state: (($v.state // "") | tostring),
                    defaultgw: (($v.defaultgw // false) == true),
                    ipv4: (($v.address // "") | tostring),
                    priority_num: (if (($v.priority // null) | type) == "number" then $v.priority else 99999 end)
                }
            ] |
            sort_by([(0 - .score), (if .defaultgw then 0 else 1 end), .priority_num]) |
            reduce .[] as $x ({}; if has($x.net) then . else .[$x.net] = $x end)
        ) as $map |

        [
            $nets[] |
            . as $n |
            ($map[$n.name] // null) as $m |
            {
                name: $n.name,
                ndms: (if $m != null then $m.id else "" end),
                description: (if $m != null then $m.description else "" end),
                type: (if $m != null then $m.type else "" end),
                state: (if $n.state != "" then $n.state elif $m != null then $m.ndms_state else "" end),
                ipv4: (if $n.ipv4 != "" then $n.ipv4 elif $m != null then $m.ipv4 else "" end),
                defaultgw: ((if $m != null then $m.defaultgw else false end) or (($defs | index($n.name)) != null)),
                _prov: (if $m == null then 2
                    elif ((($m.type + " " + $m.id) | ascii_downcase) |
                        test("pppoe|usblte|usbqmi|usbmodem|wireguard|gigabitethernet|ethernet|proxy|^isp|^wan")) then 0
                    else 1 end)
            }
        ] |
        sort_by([
            (if .name == $current then 0 else 1 end),
            (if .defaultgw then 0 else 1 end),
            ._prov,
            (if .state == "up" then 0 else 1 end),
            .name
        ]) |
        map(del(._prov))
    '

    _hu_json=""
    if [ -n "$_hu_rci" ]; then
        _hu_json=$(printf '%s' "$_hu_rci" | jq -c --arg tsv "$_hu_tsv" --arg defdevs "$_hu_defs" --arg current "$_hu_cur" "$_hu_filter" 2>/dev/null) || _hu_json=""
    fi
    if [ -z "$_hu_json" ]; then
        _hu_json=$(printf '{}' | jq -c --arg tsv "$_hu_tsv" --arg defdevs "$_hu_defs" --arg current "$_hu_cur" "$_hu_filter" 2>/dev/null) || _hu_json='[]'
    fi
    case "$_hu_json" in
        \[*\]) printf '%s' "$_hu_json" ;;
        *) printf '[]' ;;
    esac
}

# --- DNS resolution for outbound server addresses ----------------------------
# Xray resolves the flat "settings.address" domain through the router resolver
# (/etc/resolv.conf -> 127.0.0.1). When Keenetic Proxy0 is the default route
# and is being reordered/toggled, that resolver path can transiently loop or
# fail, which broke both fresh panel probes and new Xray connections to Fin.
# Resolve over the configured uplink (DoH via ppp0/ppp1) and pin the IPv4 in
# the temporary probe / applied outbound; SNI and Host stay the original domain.

hx_is_ipv4() {
    case "$1" in
        ''|*[!0-9.]*|.*|*.|*..*) return 1 ;;
    esac
    _oldifs=$IFS
    IFS=.
    set -- $1
    IFS=$_oldifs
    [ "$#" -eq 4 ] || return 1
    for _o in "$@"; do
        case "$_o" in ''|*[!0-9]*) return 1 ;; esac
        [ "${#_o}" -le 3 ] || return 1
        [ "$_o" -le 255 ] 2>/dev/null || return 1
    done
    return 0
}

hx_doh_lookup() { # host iface doh-sni doh-ip path -> IPv4 on stdout
    _dh_host="$1"; _dh_iface="$2"; _dh_sni="$3"; _dh_ip="$4"; _dh_path="$5"
    _dh_url="https://$_dh_sni$_dh_path?name=$_dh_host&type=A"
    if [ -n "$_dh_iface" ]; then
        _dh_out=$(/opt/bin/curl -sS --interface "$_dh_iface" --connect-timeout 3 --max-time 6 \
            --resolve "$_dh_sni:443:$_dh_ip" -H "accept: application/dns-json" "$_dh_url" 2>/dev/null) || return 1
    else
        _dh_out=$(/opt/bin/curl -sS --connect-timeout 3 --max-time 6 \
            --resolve "$_dh_sni:443:$_dh_ip" -H "accept: application/dns-json" "$_dh_url" 2>/dev/null) || return 1
    fi
    _dh_a=$(printf '%s' "$_dh_out" | jq -r '[.Answer[]? | select(.type == 1) | .data] | .[0] // empty' 2>/dev/null)
    hx_is_ipv4 "$_dh_a" || return 1
    printf '%s' "$_dh_a"
}

hx_resolve_host() { # $1 host [$2 iface] -> IPv4 on stdout
    _rh_host="$1"; _rh_iface="${2:-}"
    [ -n "$_rh_host" ] || return 1
    if hx_is_ipv4 "$_rh_host"; then printf '%s' "$_rh_host"; return 0; fi
    case "$_rh_host" in *[!A-Za-z0-9._-]*) return 1 ;; esac
    _rh_a=$(hx_doh_lookup "$_rh_host" "$_rh_iface" "cloudflare-dns.com" "1.1.1.1" "/dns-query" 2>/dev/null)
    if hx_is_ipv4 "$_rh_a"; then printf '%s' "$_rh_a"; return 0; fi
    _rh_a=$(nslookup "$_rh_host" 127.0.0.1 2>/dev/null | awk '
        /^Name:/ { seen = 1; next }
        seen && /^Address/ {
            for (i = 1; i <= NF; i++) if ($i ~ /^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$/) { print $i; exit }
        }')
    if hx_is_ipv4 "$_rh_a"; then printf '%s' "$_rh_a"; return 0; fi
    _rh_a=$(hx_doh_lookup "$_rh_host" "$_rh_iface" "dns.google" "8.8.8.8" "/resolve" 2>/dev/null)
    if hx_is_ipv4 "$_rh_a"; then printf '%s' "$_rh_a"; return 0; fi
    return 1
}

hx_build_outbound() { # $1 = descriptor JSON [$2 = resolved IPv4 override] -> outbound JSON on stdout
    iface=$(hx_uplink_iface)
    addr="${2:-}"
    printf '%s' "$1" | jq -c --arg iface "$iface" --arg addr "$addr" '
        . as $d |
        (try ($d.extra // "{}" | fromjson) catch {}) as $raw |
        (if (($raw | type) == "object") then $raw else {} end) as $ex |
        ($ex + (if (($d.xPadding // "") != "") and (($ex.xPaddingBytes // null) == null)
                then {xPaddingBytes: $d.xPadding} else {} end)) as $extra |
        (if (($d.security // "reality") == "reality") then
            {
                security: "reality",
                realitySettings: {
                    serverName: $d.sni,
                    fingerprint: (($d.fp // "") | if . == "" then "chrome" else . end),
                    publicKey: $d.pbk,
                    shortId: ($d.sid // ""),
                    spiderX: (($d.spx // "") | if . == "" then "/" else . end)
                }
            }
         else
            {
                security: "tls",
                tlsSettings: ({
                    serverName: (($d.sni // "") | if . == "" then $d.host else . end),
                    allowInsecure: false
                } + (if (($d.fp // "") != "") then {fingerprint: $d.fp} else {} end))
            }
         end) as $sec |
        {
            tag: "proxy",
            protocol: "vless",
            # Xray-core 26.12.22 removed the single-user "vnext" form for
            # VLESS outbounds; use flat settings (address/port/id/flow).
            settings: ({
                address: (($addr // "") | if . != "" then . else $d.host end),
                port: ($d.port | tonumber),
                id: $d.uuid,
                encryption: (($d.encryption // "") | if . == "" then "none" else . end)
            } + (if (($d.flow // "") != "") then {flow: $d.flow} else {} end)),
            streamSettings: ((
                if $d.type == "xhttp" then
                    { network: "xhttp" } + $sec + {
                        xhttpSettings: ({
                            host: ($d.hostHeader // ""),
                            path: (($d.path // "") | if . == "" then "/" else . end),
                            mode: (($d.mode // "") | if . == "" then "auto" else . end),
                            extra: $extra
                        } | with_entries(select(.key == "extra" or .value != "")))
                    }
                else
                    { network: "tcp" } + $sec + {
                        tcpSettings: { header: { type: "none" } }
                    }
                end
            ) + (if $iface != "" then {sockopt: {interface: $iface}} else {} end))
        }
    '
}

hx_outbounds_file() { # stdin: proxy outbound JSON -> full outbounds config
    _ob_iface=$(hx_uplink_iface)
    jq -s -c --arg iface "$_ob_iface" '
        {outbounds: [
            .[0],
            ({tag:"direct", protocol:"freedom"} + (
                if $iface != "" then {streamSettings:{sockopt:{interface:$iface}}} else {} end
            )),
            {tag:"block", protocol:"blackhole", settings:{response:{type:"http"}}}
        ]}
    '
}

hx_is_auto() { # $1 = server JSON; rc 0 if this is an Auto (balancer) profile
    printf '%s' "$1" | jq -e '(.kind // "") == "auto" or (.type // "") == "auto"' >/dev/null 2>&1
}

hx_build_auto_config() { # $1 = auto server JSON -> canonical sparse config on stdout
    # Starts from the provider's Auto item, keeps its outbounds/routing/observatory
    # and injects the router uplink into every VLESS outbound. Router inbounds,
    # DNS, log and policy files stay unchanged.
    iface=$(hx_uplink_iface)
    printf '%s' "$1" | jq -S -c --arg iface "$iface" '
        (.config // {}) as $cfg |
        {
            outbounds: [ ($cfg.outbounds // [])[] |
                if (type == "object" and $iface != ""
                    and ((.protocol // "") as $p | ($p != "" and $p != "blackhole" and $p != "dns"))) then
                    . as $o |
                    (($o.streamSettings // {}) | if type == "object" then . else {} end) as $ss |
                    $o + {streamSettings: ($ss + {sockopt: ((($ss.sockopt // {}) | if type == "object" then . else {} end) + {interface: $iface})})}
                else . end
            ],
            routing: ($cfg.routing // null),
            burstObservatory: ($cfg.burstObservatory // null),
            observatory: ($cfg.observatory // null)
        } | with_entries(select(.value != null))
    '
}

hx_auto_outbounds_file() { # stdin: sparse auto config -> outbounds file
    jq -c '{outbounds: .outbounds}'
}

hx_auto_extra_file() { # stdin: sparse auto config -> extra config file (routing/observatory)
    jq -c 'del(.outbounds)'
}

hx_auto_valid() { # stdin: sparse auto config; rc 0 if usable balancer config
    jq -e '
        (.outbounds | type) == "array" and (.outbounds | length) > 0 and
        ([.outbounds[] | select(type == "object" and (.protocol // "") == "vless")] | length) > 0 and
        ((.routing.balancers // []) | type) == "array" and ((.routing.balancers // []) | length) > 0
    ' >/dev/null 2>&1
}

# ---------------------------------------------------------------- Xray test

hx_make_test_dir() { # $1 = outbounds file [$2 = optional auto extra file]; echoes temp dir
    td=$(mktemp -d /tmp/hxcfg.XXXXXX) || return 1
    for f in "$HX_XRAY_CFG"/*.json; do
        [ -f "$f" ] || continue
        b=$(basename "$f")
        case "$b" in
            04_outbounds.json|07_hx_auto.json) continue ;;
        esac
        cp "$f" "$td/$b"
    done
    cp "$1" "$td/04_outbounds.json"
    if [ -n "${2:-}" ] && [ -f "${2:-}" ]; then
        cp "$2" "$td/07_hx_auto.json"
    fi
    printf '%s' "$td"
}

hx_test_outbounds() { # $1 = outbounds file [$2 = optional auto extra file]; echoes sanitized output, returns rc
    td=$(hx_make_test_dir "$1" "${2:-}") || { HX_TEST_OUT="tmp-error"; return 1; }
    out=$("$HX_XRAY_BIN" run -test -confdir "$td" 2>&1)
    rc=$?
    rm -rf "$td"
    HX_TEST_OUT=$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g' | tail -n 12 | cut -c1-300)
    return $rc
}

# ---------------------------------------------------------------- subscription fetch / parse

hx_fetch_sub() { # $1 = url; sets SUB_FILE, SUB_ERR, SUB_HTTP
    url="$1"
    hwid=$(hx_router_hwid)
    osv=$(hx_router_os_version)
    SUB_HTTP="000"
    SUB_ERR=""
    SUB_FILE="$HX_RUN/sub.$$.txt"
    raw="$HX_RUN/sub.$$.raw"
    errf="$HX_RUN/sub.$$.err"
    trim="$HX_RUN/sub.$$.trim"
    b64="$HX_RUN/sub.$$.b64"
    dec="$HX_RUN/sub.$$.dec"
    : > "$SUB_FILE"
    attempt=1
    while [ "$attempt" -le 3 ]; do
        rm -f "$raw" "$errf"
        code=$(curl -4 -sS -L --connect-timeout 8 --max-time 50 -A "$HX_SUB_UA" \
            -H "X-HWID: $hwid" -H "X-Device-OS: $HX_DEVICE_OS" \
            -H "X-Ver-OS: $osv" -H "X-Device-Model: $HX_DEVICE_MODEL" \
            -o "$raw" -w '%{http_code}' "$url" 2>"$errf") || true
        [ -n "$code" ] || code="000"
        SUB_HTTP="$code"
        sz=0
        [ -f "$raw" ] && sz=$(wc -c < "$raw" 2>/dev/null || echo 0)
        if [ "$code" = "200" ] && [ "$sz" -gt 0 ]; then break; fi
        case "$code" in
            404|401|403) break ;;
        esac
        attempt=$((attempt + 1))
        [ "$attempt" -le 3 ] && sleep 1
    done

    if [ "$SUB_HTTP" != "200" ]; then
        case "$SUB_HTTP" in
            503) SUB_ERR="Подписка временно недоступна (HTTP 503)" ;;
            404) SUB_ERR="Подписка не найдена (HTTP 404)" ;;
            401|403) SUB_ERR="Доступ к подписке запрещён (HTTP $SUB_HTTP)" ;;
            000) SUB_ERR="Сервер подписки не отвечает" ;;
            *) SUB_ERR="Ошибка загрузки подписки (HTTP $SUB_HTTP)" ;;
        esac
        rm -f "$raw" "$errf" "$trim" "$b64" "$dec"
        return 1
    fi

    tr -d '\r\n\t ' < "$raw" > "$trim"
    if grep -q 'vless://' "$trim"; then
        cp "$trim" "$dec"
    else
        tr -- '-_' '+/' < "$trim" > "$b64"
        n=$(wc -c < "$b64")
        r=$((n % 4))
        if [ "$r" -ne 0 ]; then
            pad=$((4 - r))
            printf '%*s' "$pad" '' | tr ' ' '=' >> "$b64"
        fi
        if ! base64 -d < "$b64" > "$dec" 2>/dev/null; then
            SUB_ERR="Ответ подписки не декодируется (base64)"
            rm -f "$raw" "$errf" "$trim" "$b64" "$dec"
            return 1
        fi
    fi

    grep -o 'vless://[^[:space:]]*' "$dec" 2>/dev/null | tr -d '\r' > "$SUB_FILE"
    cnt=$(wc -l < "$SUB_FILE" 2>/dev/null || echo 0)
    rm -f "$raw" "$errf" "$trim" "$b64" "$dec"
    if [ "$cnt" -eq 0 ]; then
        SUB_ERR="В ответе подписки нет VLESS-ссылок"
        return 1
    fi
    return 0
}

hx_fetch_auto_config() { # $1 = url; sets SUB_AUTO_FILE (JSON array) or returns 1
    # Happ/INCY user-agent makes the provider return the full Xray JSON profile
    # list, including the "Авто" balancer config. This is a secondary request:
    # its failure must not invalidate the regular VLESS link subscription.
    url="$1"
    hwid=$(hx_router_hwid)
    osv=$(hx_router_os_version)
    SUB_AUTO_FILE="$HX_RUN/auto.$$.json"
    raw="$HX_RUN/auto.$$.raw"
    errf="$HX_RUN/auto.$$.err"
    : > "$SUB_AUTO_FILE"
    code="000"
    attempt=1
    while [ "$attempt" -le 3 ]; do
        rm -f "$raw" "$errf"
        code=$(curl -4 -sS -L --connect-timeout 8 --max-time 50 -A "$HX_SUB_AUTO_UA" \
            -H "X-HWID: $hwid" -H "X-Device-OS: $HX_DEVICE_OS" \
            -H "X-Ver-OS: $osv" -H "X-Device-Model: $HX_DEVICE_MODEL" \
            -o "$raw" -w '%{http_code}' "$url" 2>"$errf") || true
        [ -n "$code" ] || code="000"
        if [ "$code" = "200" ] && [ -s "$raw" ]; then break; fi
        case "$code" in
            401|403|404) break ;;
        esac
        attempt=$((attempt + 1))
        [ "$attempt" -le 3 ] && sleep 1
    done
    if [ "$code" = "200" ] && [ -s "$raw" ] && jq -e 'type == "array" and length > 0' "$raw" >/dev/null 2>&1; then
        mv "$raw" "$SUB_AUTO_FILE" 2>/dev/null || cp "$raw" "$SUB_AUTO_FILE" 2>/dev/null
        chmod 600 "$SUB_AUTO_FILE" 2>/dev/null
        rm -f "$raw" "$errf"
        return 0
    fi
    rm -f "$raw" "$errf"
    return 1
}

hx_fetch_cleanup() { rm -f "$HX_RUN/sub.$$.txt" "${SUB_AUTO_FILE:-}" "$HX_RUN/auto.$$.raw" "$HX_RUN/auto.$$.err"; }

hx_router_heartbeat() {
    # Best-effort heartbeat to the admin panel.  The panel shows router
    # presence/port separately from phone clients using the router HWID.
    [ -f "$HX_STATE" ] || return 0
    command -v curl >/dev/null 2>&1 || return 0
    command -v jq >/dev/null 2>&1 || return 0
    _hb_hwid=$(hx_router_hwid 2>/dev/null)
    [ -n "$_hb_hwid" ] || return 0
    _hb_active=$(jq -r '(.active_server // "") | tostring' "$HX_STATE" 2>/dev/null)
    _hb_port=$(jq -r '(.applied.port // 0) | tostring' "$HX_STATE" 2>/dev/null)
    case "$_hb_port" in ''|*[!0-9]*) _hb_port=0 ;; esac
    _hb_mode=$(jq -r '(.applied.mode // .applied.kind // "") | tostring' "$HX_STATE" 2>/dev/null)
    _hb_server=$(jq -r '(.applied.name // "") | tostring' "$HX_STATE" 2>/dev/null | tr '\r\n\t' '   ' | cut -c1-120)
    _hb_ports=$(jq -c --arg id "$_hb_active" '
        [.subscriptions[]?.servers[]? | select((.id // "") == $id)][0] as $srv |
        if ($srv.kind // "") == "auto" and ($srv.config.outbounds | type) == "array" then
          ([$srv.config.outbounds[]? |
            select(type == "object" and (.protocol // "") == "vless") |
            (.settings.port // empty) |
            (if type == "number" then . elif type == "string" then (tonumber? // empty) else empty end)] |
            map(select(. > 0 and . <= 65535)) | unique)
        else [] end' "$HX_STATE" 2>/dev/null)
    case "$_hb_ports" in \[*\]) ;; *) _hb_ports="[]" ;; esac
    _hb_run=0
    pidof xray >/dev/null 2>&1 && _hb_run=1
    _hb_osv=$(hx_router_os_version 2>/dev/null || true)
    _hb_payload=$(jq -cn --argjson port "$_hb_port" --argjson ports "$_hb_ports" \
        --argjson xray_running "$_hb_run" --arg mode "$_hb_mode" --arg server "$_hb_server" \
        '{port:$port, ports:$ports, xray_running:$xray_running, mode:$mode, server:$server}' 2>/dev/null) || return 0
    curl -4 -sS --connect-timeout 3 --max-time 5 -A "$HX_SUB_UA" \
        -H "X-HWID: $_hb_hwid" -H "X-Device-OS: $HX_DEVICE_OS" \
        -H "X-Ver-OS: $_hb_osv" -H "X-Device-Model: $HX_DEVICE_MODEL" \
        -H "Content-Type: application/json" -X POST --data "$_hb_payload" \
        "$HX_HEARTBEAT_URL" >/dev/null 2>&1 || true
    return 0
}

hx_parse_links() { # $1 = links file -> JSONL descriptors
    awk -f "$HX_DIR/vless_parse.awk" "$1" | while IFS= read -r line; do
        [ -n "$line" ] || continue
        ok=$(printf '%s' "$line" | jq -r '.ok // false' 2>/dev/null)
        if [ "$ok" = "true" ]; then
            if ! printf '%s' "$line" | jq -e '(.extra // "{}") | fromjson | type == "object"' >/dev/null 2>&1; then
                line=$(printf '%s' "$line" | jq -c '.ok = false | .reason = "invalid-extra"')
            fi
        fi
        printf '%s\n' "$line"
    done
}

hx_srv_id() { # $1 descriptor -> stable id by logical server (survives SNI/key rotation)
    key=$(printf '%s' "$1" | jq -r '[(.name // ""),(.host // ""),(.port // ""),(.type // "")] | join("|")')
    printf 's%s' "$(printf '%s' "$key" | sha256sum | cut -c1-12)"
}

hx_active_fp() { # echoes fingerprint of the active server's current descriptor (empty if missing/invalid)
    _af_id=$(jq -r '.active_server // ""' "$HX_STATE" 2>/dev/null)
    [ -n "$_af_id" ] || return 0
    _af_srv=$(jq -c --arg id "$_af_id" '[.subscriptions[].servers[] | select(.id == $id)][0] // empty' "$HX_STATE" 2>/dev/null)
    [ -n "$_af_srv" ] || return 0
    if hx_is_auto "$_af_srv"; then
        _af_built=$(hx_build_auto_config "$_af_srv" 2>/dev/null) || return 0
        printf '%s' "$_af_built" | hx_auto_valid || return 0
    else
        _af_built=$(hx_build_outbound "$_af_srv" 2>/dev/null) || return 0
    fi
    printf '%s' "$_af_built" | sha256sum | cut -d' ' -f1
}

hx_active_stale() { # echoes true|false: does the active server's current descriptor differ from what was applied?
    a=$(jq -r '.active_server // ""' "$HX_STATE" 2>/dev/null)
    [ -n "$a" ] || { echo false; return 0; }
    fp=$(hx_active_fp)
    [ -n "$fp" ] || { echo true; return 0; }
    afp=$(jq -r '.applied.fingerprint // ""' "$HX_STATE" 2>/dev/null)
    aid=$(jq -r '.applied.server_id // ""' "$HX_STATE" 2>/dev/null)
    if [ "$fp" = "$afp" ] && [ "$aid" = "$a" ]; then echo false; else echo true; fi
}

# Convert parsed JSONL to servers JSON array; prints array. Skips are dropped.
hx_build_servers() { # $1 = parsed jsonl file
    acc="[]"
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        ok=$(printf '%s' "$d" | jq -r '.ok // false')
        [ "$ok" = "true" ] || continue
        id=$(hx_srv_id "$d")
        srv=$(printf '%s' "$d" | jq -c --arg id "$id" '
            {
                id: $id,
                name: (if (.name // "") == "" then (.host + ":" + .port) else .name end),
                host: .host,
                port: (.port | tonumber),
                uuid: .uuid,
                flow: (.flow // ""),
                security: .security,
                type: .type,
                sni: .sni,
                fp: .fp,
                pbk: .pbk,
                sid: (.sid // ""),
                spx: (.spx // "/"),
                path: (.path // ""),
                hostHeader: (.hostHeader // ""),
                mode: (.mode // ""),
                encryption: (.encryption // "none"),
                extra: (.extra // "{}"),
                xPadding: (.xPadding // ""),
                ping: null,
                ping_ts: 0
            }')
        acc=$(printf '%s' "$acc" | jq -c --argjson s "$srv" '. + [$s]')
    done < "$1"
    printf '%s' "$acc"
}

hx_build_auto_servers() { # $1 = auto subscription JSON array file -> JSON array of kind:"auto" servers
    raw="$1"
    if ! jq -e 'type == "array" and length > 0' "$raw" >/dev/null 2>&1; then
        printf '[]'
        return 0
    fi
    items="$HX_RUN/autoitems.$$.jsonl"
    if ! jq -c '.[] | select(type == "object")' "$raw" > "$items" 2>/dev/null; then
        rm -f "$items"
        printf '[]'
        return 0
    fi
    acc="[]"
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        if ! printf '%s' "$item" | jq -e '
            ((.routing.balancers // []) | type == "array" and length > 0) and
            ([.outbounds[]? | select(type == "object" and (.protocol // "") == "vless")] | length > 0)
        ' >/dev/null 2>&1; then
            continue
        fi
        name=$(printf '%s' "$item" | jq -r '.remarks // ""' 2>/dev/null | tr '\r\n\t' '   ' | sed 's/^ *//; s/ *$//')
        [ -n "$name" ] || name="Авто"
        targets=$(printf '%s' "$item" | jq -c '
            ([.routing.balancers[]? | .selector[]? | select(type == "string")] | unique) as $sel |
            if ($sel | length) > 0 then $sel
            else [.outbounds[]? | select(type == "object" and (.protocol // "") == "vless" and (.tag // "") != "") | .tag]
            end
        ' 2>/dev/null) || targets='[]'
        [ -n "$targets" ] || targets='[]'
        id="s$(printf 'auto|%s' "$name" | sha256sum | cut -c1-12)"
        if printf '%s' "$acc" | jq -e --arg id "$id" 'any(.[]; .id == $id)' >/dev/null 2>&1; then
            continue
        fi
        srv=$(printf '%s' "$item" | jq -c --arg id "$id" --arg name "$name" --argjson targets "$targets" '
            {
                id: $id, kind: "auto", name: $name,
                host: "auto", port: 0, type: "auto", security: "auto", sni: "",
                targets: $targets, config: ., ping: null, ping_ts: 0
            }')
        [ -n "$srv" ] || continue
        built=$(hx_build_auto_config "$srv" 2>/dev/null) || continue
        printf '%s' "$built" | hx_auto_valid || continue
        acc=$(printf '%s' "$acc" | jq -c --argjson s "$srv" '. + [$s]')
    done < "$items"
    rm -f "$items"
    printf '%s' "$acc"
}

hx_summary_json() { # $1 = links file, $2 = servers json -> summary object
    total=$(grep -c '^vless://' "$1" 2>/dev/null || echo 0)
    parsed=$(awk -f "$HX_DIR/vless_parse.awk" "$1" 2>/dev/null | jq -s 'length' 2>/dev/null || echo 0)
    cnt=$(printf '%s' "$2" | jq 'length')
    jq -n --argjson total "$total" --argjson ok "$cnt" --argjson seen "$parsed" \
        '{total:$total, supported:$ok, skipped:($total - $ok)}'
}

# ---------------------------------------------------------------- subscription refresh

HX_REFRESH_STALE="${HX_REFRESH_STALE:-900}"
# After a failed/partial auto refresh, retry soon instead of waiting the full interval.
HX_SUB_RETRY="${HX_SUB_RETRY:-300}"

hx_refresh_lock_acquire() { # nonblocking lock shared by manual and cron subscription refresh
    _rl="$HX_RUN/sub-refresh.lock"
    if mkdir "$_rl" 2>/dev/null; then
        now_ts > "$_rl/ts" 2>/dev/null
        return 0
    fi
    _rts=$(cat "$_rl/ts" 2>/dev/null || echo 0)
    case "$_rts" in ''|*[!0-9]*) _rts=0 ;; esac
    _rnow=$(now_ts)
    if [ $((_rnow - _rts)) -gt "$HX_REFRESH_STALE" ] 2>/dev/null; then
        rm -rf "$_rl" 2>/dev/null
        if mkdir "$_rl" 2>/dev/null; then
            now_ts > "$_rl/ts" 2>/dev/null
            return 0
        fi
    fi
    return 1
}

hx_refresh_lock_touch() { now_ts > "$HX_RUN/sub-refresh.lock/ts" 2>/dev/null || true; }

hx_refresh_lock_release() { rm -rf "$HX_RUN/sub-refresh.lock" 2>/dev/null; }

hx_sub_auto_interval() {
    _iv=$(jq -r '.sub_auto.interval // 21600' "$HX_STATE" 2>/dev/null)
    case "$_iv" in 3600|10800|21600|43200|86400) ;; *) _iv=21600 ;; esac
    printf '%s' "$_iv"
}

hx_sub_auto_sum() { # $1 = REFRESH_JSON, $2 = fallback timestamp -> summary JSON or empty
    printf '%s' "${1:-}" | jq -c --argjson fb "${2:-0}" '
        (.results // []) as $r |
        ($r | map(select(.ok == true)) | length) as $ok |
        ($r | map(select(.ok != true)) | length) as $fail |
        ($r | map(select(.ok != true) | (.error // "ошибка обновления")) | unique | join("; ") | .[0:300]) as $rerr |
        (.error // "") as $top |
        (if $rerr != "" then $rerr else ($top | .[0:300]) end) as $err |
        {
          last_status: (if $fail == 0 and $ok > 0 then "ok"
                        elif $ok > 0 then "partial"
                        elif ($r | length) == 0 and $top == "" then "empty"
                        else "error" end),
          last_error: $err,
          last_ok: $ok,
          last_fail: $fail,
          last_total: ($r | length),
          last_run: ((.ts // 0) as $t | if ($t | type) == "number" and $t > 0 then $t else $fb end)
        }' 2>/dev/null
}

hx_sub_auto_retry_at() { # $1 = last_status -> 0 for ok, otherwise now + retry delay
    case "${1:-}" in
        ok) printf '0' ;;
        *)
            _n=$(now_ts)
            printf '%s' "$((_n + HX_SUB_RETRY))"
            ;;
    esac
}

hx_sub_auto_due() { # rc 0 if automatic subscription refresh is enabled and due
    _en=$(jq -r '.sub_auto.enabled // false' "$HX_STATE" 2>/dev/null)
    [ "$_en" = "true" ] || return 1
    _cnt=$(jq -r '.subscriptions | length' "$HX_STATE" 2>/dev/null)
    case "$_cnt" in ''|*[!0-9]*) _cnt=0 ;; esac
    [ "$_cnt" -gt 0 ] || return 1
    _req=$(jq -r '.sub_auto.run_requested // 0' "$HX_STATE" 2>/dev/null)
    case "$_req" in ''|*[!0-9]*) _req=0 ;; esac
    [ "$_req" -gt 0 ] && return 0
    _retry=$(jq -r '.sub_auto.retry_at // 0' "$HX_STATE" 2>/dev/null)
    case "$_retry" in ''|*[!0-9]*) _retry=0 ;; esac
    if [ "$_retry" -gt 0 ]; then
        [ "$(now_ts)" -ge "$_retry" ]
        return $?
    fi
    _last=$(jq -r '.sub_auto.last_run // 0' "$HX_STATE" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ "$_last" -gt 0 ] || return 0
    _iv=$(hx_sub_auto_interval)
    _now=$(now_ts)
    [ $((_now - _last)) -ge "$_iv" ]
}

hx_sub_auto_json() { # normalized public sub_auto status object for /servers and settings API
    _sa_run=false
    _sa_kind=""
    if [ -d "$HX_RUN/sub-refresh.lock" ]; then
        _sa_lts=$(cat "$HX_RUN/sub-refresh.lock/ts" 2>/dev/null || echo 0)
        case "$_sa_lts" in ''|*[!0-9]*) _sa_lts=0 ;; esac
        _sa_now=$(now_ts)
        if [ $((_sa_now - _sa_lts)) -le "$HX_REFRESH_STALE" ] 2>/dev/null; then
            _sa_run=true
            _sa_kind=$(cat "$HX_RUN/sub-refresh.lock/kind" 2>/dev/null | tr -cd 'a-z' | cut -c1-16)
        fi
    fi
    jq -c --argjson running "$_sa_run" --arg running_kind "$_sa_kind" --argjson now "$(now_ts)" '
        (.sub_auto // {}) as $a |
        ($a.enabled // false) as $en |
        ($a.interval // 21600) as $iv |
        ($a.last_run // 0) as $lr |
        ($a.run_requested // 0) as $req |
        ($a.retry_at // 0) as $ra |
        ([3600,10800,21600,43200,86400] | index($a.interval // 21600) != null) as $iv_ok |
        {
          enabled:$en,
          interval:(if $iv_ok then $iv else 21600 end),
          last_run:$lr,
          last_status:($a.last_status // ""),
          last_error:($a.last_error // ""),
          last_trigger:($a.last_trigger // ""),
          last_ok:($a.last_ok // 0),
          last_fail:($a.last_fail // 0),
          last_total:($a.last_total // 0),
          retry_at:$ra,
          run_requested:$req,
          running:$running,
          running_kind:$running_kind,
          now:$now,
          next_run:(if ($en and ((.subscriptions // []) | length) > 0) then
                      (if $req > 0 then $now
                       elif $ra > 0 then $ra
                       elif $lr > 0 then ($lr + (if $iv_ok then $iv else 21600 end))
                       else $now end)
                    else 0 end)
        }' "$HX_STATE" 2>/dev/null \
        || printf '%s' '{"enabled":false,"interval":21600,"last_run":0,"last_status":"","last_error":"","last_trigger":"","last_ok":0,"last_fail":0,"last_total":0,"retry_at":0,"run_requested":0,"running":false,"running_kind":"","now":0,"next_run":0}'
}

# ---------------------------------------------------------------- auto-apply changed active server

HX_AUTO_APPLY_RETRY="${HX_AUTO_APPLY_RETRY:-1800}" # retry interval after a failed automatic apply (same descriptor)

hx_auto_apply_enabled() { # rc 0 when the active server is reapplied after its subscription descriptor changes (default: on)
    _aae=$(jq -r 'if (.auto_apply | type) == "object" and (.auto_apply | has("enabled")) then ((.auto_apply.enabled == true) | tostring) else "true" end' "$HX_STATE" 2>/dev/null)
    [ "$_aae" = "true" ]
}

hx_auto_apply_json() { # normalized public auto_apply status object for /servers and settings API
    jq -c --argjson now "$(now_ts)" --argjson retry "${HX_AUTO_APPLY_RETRY:-1800}" '
        (if (.auto_apply | type) == "object" then .auto_apply else {} end) as $a |
        {
          enabled: (if ($a | has("enabled")) then ($a.enabled == true) else true end),
          last_run: ($a.last_run // 0),
          last_status: ($a.last_status // ""),
          last_error: ($a.last_error // ""),
          last_server: ($a.last_server // ""),
          last_server_name: ($a.last_server_name // ""),
          last_trigger: ($a.last_trigger // ""),
          retry_at: (if ($a.last_status // "") == "error" and (($a.fail_ts // 0) > 0)
                     then (($a.fail_ts // 0) + $retry) else 0 end),
          now: $now
        }' "$HX_STATE" 2>/dev/null \
        || printf '%s' "{\"enabled\":true,\"last_run\":0,\"last_status\":\"\",\"last_error\":\"\",\"last_server\":\"\",\"last_server_name\":\"\",\"last_trigger\":\"\",\"retry_at\":0,\"now\":0}"
}

hx_auto_apply_tick() { # $1 trigger (refresh|periodic); assumes state lock held. Reapplies active server if its descriptor changed.
    _aat_trig="${1:-periodic}"
    hx_auto_apply_enabled || return 0
    _aat_id=$(jq -r '.active_server // ""' "$HX_STATE" 2>/dev/null)
    [ -n "$_aat_id" ] || return 0
    [ "$(hx_active_stale)" = "true" ] || return 0
    _aat_fp=$(hx_active_fp)
    _aat_key="$_aat_id:$_aat_fp"
    _aat_now=$(now_ts)
    _aat_prev_fp=$(jq -r 'if (.auto_apply | type) == "object" then (.auto_apply.fail_fp // "") else "" end' "$HX_STATE" 2>/dev/null)
    _aat_prev_ts=$(jq -r 'if (.auto_apply | type) == "object" then (.auto_apply.fail_ts // 0) else 0 end' "$HX_STATE" 2>/dev/null)
    case "$_aat_prev_ts" in ''|*[!0-9]*) _aat_prev_ts=0 ;; esac
    # Same still-broken descriptor: wait before retrying so cron does not hammer a bad server.
    if [ "$_aat_prev_fp" = "$_aat_key" ] && [ "$_aat_prev_ts" -gt 0 ] \
        && [ $((_aat_now - _aat_prev_ts)) -lt "$HX_AUTO_APPLY_RETRY" ] 2>/dev/null; then
        return 0
    fi
    _aat_name=$(jq -r --arg id "$_aat_id" '[.subscriptions[].servers[] | select(.id == $id)][0].name // ""' "$HX_STATE" 2>/dev/null)
    hx_log "auto-apply start server=$_aat_id trigger=$_aat_trig"
    if hx_apply_server "$_aat_id"; then
        jq --argjson ts "$(now_ts)" --arg trig "$_aat_trig" --arg id "$_aat_id" --arg name "$_aat_name" '
            .auto_apply = ((if (.auto_apply | type) == "object" then .auto_apply else {} end) + {
                last_run:$ts, last_status:"ok", last_error:"", last_server:$id,
                last_server_name:$name, last_trigger:$trig, fail_fp:"", fail_ts:0
            })' "$HX_STATE" | hx_state_save || true
        hx_log "auto-apply ok server=$_aat_id trigger=$_aat_trig"
        return 0
    fi
    _aat_err=$(printf '%s' "${APPLY_OUT:-apply failed}" | tr '\r\n' '  ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-180)
    jq --argjson ts "$_aat_now" --arg trig "$_aat_trig" --arg id "$_aat_id" --arg name "$_aat_name" --arg fp "$_aat_key" --arg err "$_aat_err" '
        .auto_apply = ((if (.auto_apply | type) == "object" then .auto_apply else {} end) + {
            last_run:$ts, last_status:"error", last_error:$err, last_server:$id,
            last_server_name:$name, last_trigger:$trig, fail_fp:$fp, fail_ts:$ts
        })' "$HX_STATE" | hx_state_save || true
    hx_log "auto-apply failed server=$_aat_id trigger=$_aat_trig err=$_aat_err"
    return 1
}

# ---------------------------------------------------------------- panel self-update (GitHub)

hx_app_version_valid() { # $1 = version string
    case "${1:-}" in
        ''|*[!A-Za-z0-9._+-]*) return 1 ;;
    esac
    [ "${#1}" -le 40 ]
}

hx_app_update_interval() {
    _aiv=$(jq -r '.app_update.interval // 21600' "$HX_STATE" 2>/dev/null)
    case "$_aiv" in 3600|10800|21600|43200|86400) ;; *) _aiv=21600 ;; esac
    printf '%s' "$_aiv"
}

hx_app_update_due() { # rc 0 if auto-update is enabled and due (or a newer version is known)
    _aden=$(jq -r '.app_update.enabled // false' "$HX_STATE" 2>/dev/null)
    [ "$_aden" = "true" ] || return 1
    _aav=$(jq -r '.app_update.available // false' "$HX_STATE" 2>/dev/null)
    [ "$_aav" = "true" ] && return 0
    _alast=$(jq -r '.app_update.last_check // 0' "$HX_STATE" 2>/dev/null)
    case "$_alast" in ''|*[!0-9]*) _alast=0 ;; esac
    [ "$_alast" -gt 0 ] || return 0
    _aiv=$(hx_app_update_interval)
    _anow=$(now_ts)
    [ $((_anow - _alast)) -ge "$_aiv" ]
}

hx_app_update_lock_fresh() {
    [ -d "$HX_APP_UPDATE_LOCK" ] || return 1
    _alts=$(cat "$HX_APP_UPDATE_LOCK/ts" 2>/dev/null || echo 0)
    case "$_alts" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_alts" -gt 0 ] || return 1
    [ $(( $(now_ts) - _alts )) -le "$HX_APP_UPDATE_STALE" ] 2>/dev/null
}

hx_app_update_running_kind() { # prints check|manual|auto when an update worker is active
    hx_app_update_lock_fresh || return 1
    _akind=$(cat "$HX_APP_UPDATE_LOCK/kind" 2>/dev/null | tr -cd 'a-z' | cut -c1-16)
    [ -n "$_akind" ] || _akind="update"
    printf '%s' "$_akind"
    return 0
}

hx_app_update_lock_acquire() { # $1 = kind (check|manual|auto); nonblocking with stale cleanup
    _anew="${1:-auto}"
    _alk="$HX_APP_UPDATE_LOCK"
    if mkdir "$_alk" 2>/dev/null; then
        now_ts > "$_alk/ts" 2>/dev/null
        printf '%s' "$_anew" > "$_alk/kind" 2>/dev/null
        return 0
    fi
    _alts=$(cat "$_alk/ts" 2>/dev/null || echo 0)
    case "$_alts" in ''|*[!0-9]*) _alts=0 ;; esac
    if [ "$_alts" = "0" ] || [ $(( $(now_ts) - _alts )) -gt "$HX_APP_UPDATE_STALE" ] 2>/dev/null; then
        rm -rf "$_alk" 2>/dev/null
        if mkdir "$_alk" 2>/dev/null; then
            now_ts > "$_alk/ts" 2>/dev/null
            printf '%s' "$_anew" > "$_alk/kind" 2>/dev/null
            return 0
        fi
    fi
    return 1
}

hx_app_update_lock_touch() {
    [ -d "$HX_APP_UPDATE_LOCK" ] && now_ts > "$HX_APP_UPDATE_LOCK/ts" 2>/dev/null || true
}

hx_app_update_lock_release() {
    rm -rf "$HX_APP_UPDATE_LOCK" 2>/dev/null || true
}

hx_app_update_fetch_remote() { # prints remote VERSION; sets APP_UPDATE_ERR on failure
    APP_UPDATE_ERR=""
    _aremote=""
    if command -v curl >/dev/null 2>&1; then
        _aremote=$(curl -4 -fsSL --connect-timeout 6 --max-time 20 "$HX_APP_VERSION_URL" 2>/dev/null)
    fi
    if [ -z "$_aremote" ] && command -v wget >/dev/null 2>&1; then
        _avtmp="$HX_RUN/app-version.$$"
        if wget -4 -q -T 12 -O "$_avtmp" "$HX_APP_VERSION_URL" 2>/dev/null; then
            _aremote=$(cat "$_avtmp" 2>/dev/null)
        fi
        rm -f "$_avtmp" 2>/dev/null || true
    fi
    _aremote=$(printf '%s' "$_aremote" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    if ! hx_app_version_valid "$_aremote"; then
        APP_UPDATE_ERR="GitHub недоступен или версия не найдена"
        return 1
    fi
    printf '%s' "$_aremote"
    return 0
}

hx_app_update_check() { # rc 0 ok, 1 fetch error, 2 state save error; result in state.app_update
    _acl=$(hx_app_version)
    _acr=""
    _ace=""
    _acok=0
    if _acr=$(hx_app_update_fetch_remote); then
        _acok=1
        _acavail=false
        [ "$_acr" != "$_acl" ] && _acavail=true
    else
        _ace="${APP_UPDATE_ERR:-Не удалось проверить обновления}"
        _acavail=""
    fi
    _acts=$(now_ts)
    _acsaved=0
    if hx_lock; then
        if jq --argjson ts "$_acts" --arg remote "$_acr" --arg err "$_ace" --arg avail "$_acavail" '
            (.app_update // {}) as $a |
            (if $remote != "" then {last_check:$ts, remote_version:$remote, available:($avail == "true"), check_error:""}
             else {last_check:$ts, check_error:$err} end) as $chk |
            .app_update = ($a + $chk) | .updated = $ts' "$HX_STATE" | hx_state_save; then
            _acsaved=1
        fi
        hx_unlock
    fi
    if [ "$_acsaved" != "1" ]; then
        APP_UPDATE_ERR="Не удалось сохранить состояние"
        return 2
    fi
    if [ "$_acok" = "1" ]; then
        return 0
    fi
    APP_UPDATE_ERR="$_ace"
    return 1
}

hx_app_update_json() { # normalized public app_update status object
    _aurun=false
    _aukind=""
    if _aukind=$(hx_app_update_running_kind); then
        _aurun=true
    else
        _aukind=""
    fi
    _aulocal=$(hx_app_version)
    jq -c --arg local "$_aulocal" --argjson running "$_aurun" --arg kind "$_aukind" --argjson now "$(now_ts)" --arg repo "$HX_APP_REPO" --arg branch "$HX_APP_BRANCH" '
        (.app_update // {}) as $a |
        ($a.enabled // false) as $en |
        ($a.interval // 21600) as $iv |
        ([3600,10800,21600,43200,86400] | index($a.interval // 21600) != null) as $iv_ok |
        ($a.last_check // 0) as $lc |
        {
          enabled:$en,
          interval:(if $iv_ok then $iv else 21600 end),
          local_version:$local,
          remote_version:($a.remote_version // ""),
          available:($a.available // false),
          last_check:$lc,
          check_error:($a.check_error // ""),
          last_run:($a.last_run // 0),
          last_status:($a.last_status // ""),
          last_error:($a.last_error // ""),
          last_trigger:($a.last_trigger // ""),
          last_from:($a.last_from // ""),
          last_to:($a.last_to // ""),
          running:$running,
          running_kind:$kind,
          now:$now,
          repo:$repo,
          branch:$branch,
          next_check:(if $en then (if $lc > 0 then ($lc + (if $iv_ok then $iv else 21600 end)) else $now end) else 0 end)
        }' "$HX_STATE" 2>/dev/null \
        || printf '{"enabled":false,"interval":21600,"local_version":"%s","remote_version":"","available":false,"last_check":0,"check_error":"","last_run":0,"last_status":"","last_error":"","last_trigger":"","last_from":"","last_to":"","running":false,"running_kind":"","now":0,"repo":"%s","branch":"%s","next_check":0}' "$_aulocal" "$HX_APP_REPO" "$HX_APP_BRANCH"
}

# ---------------------------------------------------------------- Xray core update

hx_xray_update_lock_fresh() {
    [ -d "$HX_XRAY_UPDATE_LOCK" ] || return 1
    _xlts=$(cat "$HX_XRAY_UPDATE_LOCK/ts" 2>/dev/null || echo 0)
    case "$_xlts" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_xlts" -gt 0 ] || return 1
    [ $(( $(now_ts) - _xlts )) -le "$HX_XRAY_UPDATE_STALE" ] 2>/dev/null
}

hx_xray_update_running_kind() { # prints check|manual when an Xray update worker is active
    hx_xray_update_lock_fresh || return 1
    _xlkind=$(cat "$HX_XRAY_UPDATE_LOCK/kind" 2>/dev/null | tr -cd 'a-z' | cut -c1-16)
    [ -n "$_xlkind" ] || _xlkind="update"
    printf '%s' "$_xlkind"
    return 0
}

hx_xray_update_lock_acquire() { # $1 = kind (check|manual); nonblocking with stale cleanup
    _xlnew="${1:-manual}"
    _xllk="$HX_XRAY_UPDATE_LOCK"
    if mkdir "$_xllk" 2>/dev/null; then
        now_ts > "$_xllk/ts" 2>/dev/null
        printf '%s' "$_xlnew" > "$_xllk/kind" 2>/dev/null
        return 0
    fi
    _xlts=$(cat "$_xllk/ts" 2>/dev/null || echo 0)
    case "$_xlts" in ''|*[!0-9]*) _xlts=0 ;; esac
    if [ "$_xlts" = "0" ] || [ $(( $(now_ts) - _xlts )) -gt "$HX_XRAY_UPDATE_STALE" ] 2>/dev/null; then
        rm -rf "$_xllk" 2>/dev/null
        if mkdir "$_xllk" 2>/dev/null; then
            now_ts > "$_xllk/ts" 2>/dev/null
            printf '%s' "$_xlnew" > "$_xllk/kind" 2>/dev/null
            return 0
        fi
    fi
    return 1
}

hx_xray_update_lock_touch() {
    [ -d "$HX_XRAY_UPDATE_LOCK" ] && now_ts > "$HX_XRAY_UPDATE_LOCK/ts" 2>/dev/null || true
}

hx_xray_update_lock_release() {
    rm -rf "$HX_XRAY_UPDATE_LOCK" 2>/dev/null || true
}

hx_xray_arch() {
    _xarch_m=$(uname -m 2>/dev/null || echo "")
    case "$_xarch_m" in
        mips|mipsel|mipsle|mips32le) printf 'mipsel' ;;
        aarch64|arm64|arm64-v8a) printf 'aarch64' ;;
        *) return 1 ;;
    esac
}

hx_xray_version_valid() {
    printf '%s' "${1:-}" | grep -q '^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$'
}

hx_xray_ver_gt() { # rc 0 if version $1 > version $2
    awk -v a="${1:-0.0.0}" -v b="${2:-0.0.0}" 'BEGIN {
        split(a, x, "."); split(b, y, ".");
        for (i = 1; i <= 3; i++) {
            if (x[i] + 0 > y[i] + 0) exit 0;
            if (x[i] + 0 < y[i] + 0) exit 1;
        }
        exit 1;
    }'
}

hx_xray_fetch_official_version() { # prints latest XTLS/Xray-core release version (without v)
    _xoeff=""
    if command -v curl >/dev/null 2>&1; then
        _xoeff=$(curl -4 -fsSLI --connect-timeout 8 --max-time 20 -o /dev/null -w '%{url_effective}' "$HX_XRAY_RELEASES_URL" 2>/dev/null) || _xoeff=""
        [ -n "$_xoeff" ] || _xoeff=$(curl -4 -fsSL --connect-timeout 8 --max-time 25 -o /dev/null -w '%{url_effective}' "$HX_XRAY_RELEASES_URL" 2>/dev/null) || _xoeff=""
    fi
    _xover=$(printf '%s' "$_xoeff" | sed 's#/*$##; s#^.*/##; s#^v##')
    hx_xray_version_valid "$_xover" || return 1
    printf '%s' "$_xover"
}

hx_xray_fetch_light_version() { # $1 = arch (mipsel|aarch64) -> version of bundled UPX binary
    _xarch="$1"
    _xlight_path="light/XRAY_VERSION"
    [ "$_xarch" = "aarch64" ] && _xlight_path="light-arm64/XRAY_VERSION"
    _xlv=$(curl -4 -fsSL --connect-timeout 8 --max-time 20 "$HX_XRAY_RAW_BASE/$_xlight_path" 2>/dev/null | tr -d '\r\n ')
    hx_xray_version_valid "$_xlv" || return 1
    printf '%s' "$_xlv"
}

hx_xray_update_pick() { # sets XRAY_PICK_SOURCE/TARGET/LATEST/ARCH; XRAY_UPDATE_ERR on failure
    XRAY_PICK_SOURCE=""; XRAY_PICK_TARGET=""; XRAY_PICK_LATEST=""; XRAY_PICK_ARCH=""
    XRAY_UPDATE_ERR=""
    _xparch=$(hx_xray_arch 2>/dev/null) || { XRAY_UPDATE_ERR="Неподдерживаемая архитектура роутера"; return 1; }
    XRAY_PICK_ARCH="$_xparch"
    _xplatest=$(hx_xray_fetch_official_version 2>/dev/null) || { XRAY_UPDATE_ERR="GitHub недоступен: не удалось узнать последнюю версию Xray"; return 1; }
    XRAY_PICK_LATEST="$_xplatest"
    _xpfree=$(df -Pk /opt 2>/dev/null | awk 'NR==2 {print $4}')
    case "$_xpfree" in ''|*[!0-9]*) _xpfree=0 ;; esac
    _xpoldkb=0
    if [ -f "$HX_XRAY_BIN" ]; then
        _xpoldkb=$(wc -c < "$HX_XRAY_BIN" 2>/dev/null | awk '{print int($1/1024)}')
        case "$_xpoldkb" in ''|*[!0-9]*) _xpoldkb=0 ;; esac
    fi
    if [ $((_xpfree + _xpoldkb)) -ge 40000 ]; then
        XRAY_PICK_SOURCE="official"
        XRAY_PICK_TARGET="$_xplatest"
    else
        _xplight=$(hx_xray_fetch_light_version "$_xparch" 2>/dev/null) || { XRAY_UPDATE_ERR="Не удалось получить версию облегчённой сборки Xray"; return 1; }
        XRAY_PICK_SOURCE="light"
        XRAY_PICK_TARGET="$_xplight"
    fi
    return 0
}

hx_xray_update_check() { # rc 0 ok, 1 fetch error, 2 state save error; result in state.xray_update
    _xcur=$(hx_xray_version_num 2>/dev/null || true)
    _xok=0
    _xerr=""
    _xavail=false
    if hx_xray_update_pick; then
        _xok=1
        if [ -z "$_xcur" ] || hx_xray_ver_gt "$XRAY_PICK_TARGET" "$_xcur"; then
            _xavail=true
        fi
    else
        _xerr="${XRAY_UPDATE_ERR:-Не удалось проверить версию Xray}"
    fi
    _xts=$(now_ts)
    _xsaved=0
    if hx_lock; then
        if jq --argjson ts "$_xts" --argjson ok "$_xok" --arg latest "$XRAY_PICK_LATEST" \
            --arg target "$XRAY_PICK_TARGET" --arg source "$XRAY_PICK_SOURCE" --arg arch "$XRAY_PICK_ARCH" \
            --arg err "$_xerr" --arg avail "$_xavail" '
            (.xray_update // {}) as $x |
            (if $ok == 1 then
                $x + {last_check:$ts, latest_version:$latest, target_version:$target,
                      source:$source, arch:$arch, available:($avail == "true"), check_error:""}
             else
                $x + {last_check:$ts, check_error:$err}
             end) as $new |
            .xray_update = $new | .updated = $ts' "$HX_STATE" | hx_state_save; then
            _xsaved=1
        fi
        hx_unlock
    fi
    if [ "$_xsaved" != "1" ]; then
        XRAY_UPDATE_ERR="Не удалось сохранить состояние"
        return 2
    fi
    if [ "$_xok" = "1" ]; then
        return 0
    fi
    XRAY_UPDATE_ERR="$_xerr"
    return 1
}

hx_xray_update_json() { # normalized public xray_update status object
    _xurun=false
    _xukind=""
    if _xukind=$(hx_xray_update_running_kind); then
        _xurun=true
    else
        _xukind=""
    fi
    _xulocal=$(hx_xray_version_num 2>/dev/null || true)
    _xuarch=$(hx_xray_arch 2>/dev/null || true)
    jq -c --arg local "$_xulocal" --arg curarch "$_xuarch" \
        --argjson running "$_xurun" --arg kind "$_xukind" --argjson now "$(now_ts)" '
        (.xray_update // {}) as $x |
        {
          local_version:$local,
          latest_version:($x.latest_version // ""),
          target_version:($x.target_version // ""),
          source:($x.source // ""),
          arch:(if ($x.arch // "") != "" then $x.arch else $curarch end),
          available:($x.available // false),
          last_check:($x.last_check // 0),
          check_error:($x.check_error // ""),
          last_run:($x.last_run // 0),
          last_status:($x.last_status // ""),
          last_error:($x.last_error // ""),
          last_from:($x.last_from // ""),
          last_to:($x.last_to // ""),
          last_source:($x.last_source // ""),
          backup:($x.backup // ""),
          running:$running,
          running_kind:$kind,
          now:$now
        }' "$HX_STATE" 2>/dev/null \
        || printf '{"local_version":"%s","latest_version":"","target_version":"","source":"","arch":"%s","available":false,"last_check":0,"check_error":"","last_run":0,"last_status":"","last_error":"","last_from":"","last_to":"","last_source":"","backup":"","running":false,"running_kind":"","now":0}' "$_xulocal" "$_xuarch"
}

hx_subs_refresh() { # $1 optional subscription id ("" = all); caller holds refresh lock.
    # 0 done (REFRESH_JSON set), 1 no targeting subscriptions, 2 state save failed, 3 state lock busy
    _sr_want="${1:-}"
    _sr_targets=$(jq -r --arg id "$_sr_want" '.subscriptions[] | select($id == "" or .id == $id) | [.id,.url] | @tsv' "$HX_STATE" 2>/dev/null)
    if [ -z "$_sr_targets" ]; then
        REFRESH_JSON=""
        return 1
    fi
    rm -f "$HX_RUN"/refresh.$$.*
    printf '%s\n' "$_sr_targets" | while IFS='	' read -r sid surl; do
        [ -n "$sid" ] || continue
        hx_refresh_lock_touch
        if hx_fetch_sub "$surl"; then
            hx_parse_links "$SUB_FILE" > "$HX_RUN/refresh.$$.$sid.jsonl"
            hx_build_servers "$HX_RUN/refresh.$$.$sid.jsonl" > "$HX_RUN/refresh.$$.$sid.servers"
            hx_summary_json "$SUB_FILE" "$(cat "$HX_RUN/refresh.$$.$sid.servers")" > "$HX_RUN/refresh.$$.$sid.sum"
            if hx_fetch_auto_config "$surl"; then
                if hx_build_auto_servers "$SUB_AUTO_FILE" > "$HX_RUN/refresh.$$.$sid.auto" 2>/dev/null \
                    && jq -e 'type == "array"' "$HX_RUN/refresh.$$.$sid.auto" >/dev/null 2>&1; then
                    echo ok > "$HX_RUN/refresh.$$.$sid.autook"
                else
                    rm -f "$HX_RUN/refresh.$$.$sid.auto"
                fi
            fi
            echo ok > "$HX_RUN/refresh.$$.$sid.status"
        else
            echo "$SUB_ERR" > "$HX_RUN/refresh.$$.$sid.error"
            echo err > "$HX_RUN/refresh.$$.$sid.status"
        fi
        hx_fetch_cleanup
    done
    if ! hx_lock; then
        rm -f "$HX_RUN"/refresh.$$.*
        REFRESH_JSON='{"ok":false,"error":"Панель занята, повторите"}'
        return 3
    fi
    ts=$(now_ts); tmp="$HX_RUN/statework.$$"; cp "$HX_STATE" "$tmp"
    for pf in "$HX_RUN"/refresh.$$.*.status; do
        [ -f "$pf" ] || continue
        base=$(basename "$pf"); base=${base#refresh.$$.}; sid=${base%.status}
        st=$(cat "$pf")
        if [ "$st" = "ok" ]; then
            cnt=$(jq 'length' "$HX_RUN/refresh.$$.$sid.servers" 2>/dev/null || echo 0)
            sum=$(cat "$HX_RUN/refresh.$$.$sid.sum" 2>/dev/null || echo '{}')
            if [ "$cnt" -gt 0 ]; then
                newreg=$(cat "$HX_RUN/refresh.$$.$sid.servers")
                acnt=$(jq --arg sid "$sid" '[.subscriptions[] | select(.id == $sid) | .servers[] | select((.kind // "") == "auto")] | length' "$tmp" 2>/dev/null || echo 0)
                if [ -f "$HX_RUN/refresh.$$.$sid.autook" ] && [ -f "$HX_RUN/refresh.$$.$sid.auto" ]; then
                    has_auto=true
                    newauto=$(cat "$HX_RUN/refresh.$$.$sid.auto")
                    acnt=$(printf '%s' "$newauto" | jq 'length' 2>/dev/null || echo 0)
                else
                    has_auto=false
                    newauto='[]'
                fi
                jq -c --arg sid "$sid" --argjson ts "$ts" --argjson new "$newreg" --argjson auto "$newauto" --argjson has_auto "$has_auto" --argjson sum "$sum" '
                    .subscriptions |= map(if .id == $sid then
                        .last_fetch = $ts | .last_status = "ok" | .last_error = "" |
                        .total = $sum.total | .skipped = $sum.skipped |
                        ((.servers | map({key: .id, value: .}) | from_entries)) as $old |
                        ([.servers[] | select((.kind // "") == "auto")] | if $has_auto then $auto else . end) as $kept_auto |
                        ([$new[] | .ping = ($old[.id].ping // null) | .ping_ts = ($old[.id].ping_ts // 0)]) as $regular_new |
                        .servers = ($regular_new + ($kept_auto | map(. + {ping: null, ping_ts: 0})))
                    else . end)' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
                printf '[]' | jq -c --arg sid "$sid" --argjson sum "$sum" --argjson cnt "$cnt" --argjson ac "$acnt" \
                    '.[0] = {id:$sid, ok:true, servers:$cnt, auto_count:$ac, total:$sum.total, skipped:$sum.skipped}' > "$HX_RUN/refresh.$$.$sid.result"
            else
                jq -c --arg sid "$sid" --argjson ts "$ts" '
                    .subscriptions |= map(if .id == $sid then .last_status = "empty" | .last_error = "Нет поддерживаемых серверов, оставлен кэш" | .last_fetch = $ts else . end)' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
                printf '[]' | jq -c --arg sid "$sid" '. + [{id:$sid, ok:false, error:"Нет поддерживаемых серверов, оставлен кэш"}]' > "$HX_RUN/refresh.$$.$sid.result"
            fi
        else
            emsg=$(cat "$HX_RUN/refresh.$$.$sid.error" 2>/dev/null || echo "Ошибка загрузки")
            jq -c --arg sid "$sid" --argjson ts "$ts" --arg e "$emsg" '
                .subscriptions |= map(if .id == $sid then .last_status = "error" | .last_error = $e | .last_fetch = $ts else . end)' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
            printf '[]' | jq -c --arg sid "$sid" --arg e "$emsg" '. + [{id:$sid, ok:false, error:$e}]' > "$HX_RUN/refresh.$$.$sid.result"
        fi
    done
    jq -c --argjson ts "$ts" '
        . as $root |
        (if (($root.active_server // "") != "" and ([$root.subscriptions[]? | .servers[]?.id] | index($root.active_server)) == null)
         then .active_server = "" | .active_sub = ""
         else . end) |
        .updated = $ts' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
    if ! cat "$tmp" | hx_state_save; then
        hx_unlock
        rm -f "$HX_RUN"/refresh.$$.* "$tmp" "$tmp.2"
        REFRESH_JSON='{"ok":false,"error":"Не удалось сохранить состояние"}'
        return 2
    fi
    results=$(cat "$HX_RUN"/refresh.$$.*.result 2>/dev/null | jq -s -c 'add // []')
    [ -n "$results" ] || results="[]"
    rm -f "$HX_RUN"/refresh.$$.* "$tmp" "$tmp.2"
    hx_unlock
    # A refresh can rotate parameters of the active server: reapply it when auto-apply is on.
    if hx_auto_apply_enabled && [ "$(hx_active_stale)" = "true" ]; then
        if hx_lock; then
            hx_auto_apply_tick refresh || true
            hx_unlock
        fi
    fi
    REFRESH_JSON=$(jq -cn --argjson r "$results" --argjson ts "$(now_ts)" '{ok:true, results:$r, ts:$ts}')
    return 0
}

# ---------------------------------------------------------------- ping

hx_ping_host() { # $1 host $2 port -> integer ms or empty
    h="$1"
    case "$h" in *:*) h="[$h]" ;; esac
    out=$(curl -s -o /dev/null --connect-timeout 2 --max-time 3 -w '%{time_connect}' "http://$h:$2/" 2>/dev/null)
    case "$out" in
        ''|0|0.000000) return 0 ;;
    esac
    awk -v v="$out" 'BEGIN { printf "%.0f", v * 1000 }'
}

# ---------------------------------------------------------------- xkeen control

hx_strip_ansi() { tr -d '\033' | sed 's/\[[0-9;]*m//g'; }

hx_wait_xray() { # $1 = desired state up|down; default timeout 15s
    want="$1"
    i=0
    while [ "$i" -lt 30 ]; do
        if [ "$want" = "up" ]; then
            if hx_xray_running && hx_port_listening 1181; then return 0; fi
        else
            if ! hx_xray_running && ! hx_port_listening 1181; then return 0; fi
        fi
        sleep 0.5 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    return 1
}

hx_xkeen_action() { # $1 start|stop|restart; sets XKEEN_OUT; returns 0 on verified state
    action="$1"
    case "$action" in start|stop|restart) ;; *) XKEEN_OUT="invalid action"; return 1 ;; esac
    # NOTE: never capture S99xkeen through a pipe: it starts xray in the background,
    # xray inherits the pipe and command substitution would block until xray exits.
    hxout="$HX_RUN/xkeen.out.$$"
    "$HX_XKEEN_INIT" "$action" > "$hxout" 2>&1 < /dev/null
    rc=$?
    XKEEN_OUT=$(hx_strip_ansi < "$hxout" 2>/dev/null | tail -n 25 | cut -c1-300)
    rm -f "$hxout"
    hx_log "xkeen $action rc=$rc"
    case "$action" in
        stop)
            hx_wait_xray down || { XKEEN_OUT="Xray всё ещё запущен после остановки"; return 1; }
            ;;
        start|restart)
            hx_wait_xray up || { XKEEN_OUT="Xray не запустился или порт 1181 не слушается"; return 1; }
            ;;
    esac
    [ "$rc" -eq 0 ] || return 1
    return 0
}

# ---------------------------------------------------------------- apply server

hx_apply_server() { # $1 = server id; assumes state lock held. sets APPLY_OUT
    id="$1"
    srv=$(jq -c --arg id "$id" '[.subscriptions[].servers[] | select(.id == $id)][0] // empty' "$HX_STATE")
    if [ -z "$srv" ]; then APPLY_OUT="Сервер не найден"; return 1; fi

    tmpcfg="$HX_RUN/outbounds.$$.json"
    tmpextra="$HX_RUN/autoextra.$$.json"
    rm -f "$tmpcfg" "$tmpextra"
    mode="vless"
    built=""
    outbound=""
    pinned=""

    if hx_is_auto "$srv"; then
        mode="auto"
        built=$(hx_build_auto_config "$srv" 2>/dev/null) || {
            rm -f "$tmpcfg" "$tmpextra"; APPLY_OUT="Не удалось собрать авто-конфиг"; return 1
        }
        if ! printf '%s' "$built" | hx_auto_valid; then
            rm -f "$tmpcfg" "$tmpextra"; APPLY_OUT="Некорректный авто-конфиг"; return 1
        fi
        printf '%s' "$built" | hx_auto_outbounds_file > "$tmpcfg" || {
            rm -f "$tmpcfg" "$tmpextra"; APPLY_OUT="Не удалось собрать авто-конфиг"; return 1
        }
        printf '%s' "$built" | hx_auto_extra_file > "$tmpextra" || {
            rm -f "$tmpcfg" "$tmpextra"; APPLY_OUT="Не удалось собрать авто-конфиг"; return 1
        }
        if ! jq -e '.outbounds | type == "array" and length > 0' "$tmpcfg" >/dev/null 2>&1 \
            || ! jq -e 'type == "object"' "$tmpextra" >/dev/null 2>&1; then
            rm -f "$tmpcfg" "$tmpextra"; APPLY_OUT="Некорректный авто-конфиг"; return 1
        fi
    else
        outbound=$(hx_build_outbound "$srv") || {
            rm -f "$tmpcfg" "$tmpextra"; APPLY_OUT="Не удалось собрать outbound"; return 1
        }
        live_outbound="$outbound"
        apply_host=$(printf '%s' "$srv" | jq -r '.host // ""' 2>/dev/null)
        apply_iface=$(hx_uplink_iface)
        if [ -n "$apply_host" ] && apply_addr=$(hx_resolve_host "$apply_host" "$apply_iface" 2>/dev/null) && [ -n "$apply_addr" ]; then
            pinned="$apply_addr"
            live_outbound=$(hx_build_outbound "$srv" "$apply_addr" 2>/dev/null) || live_outbound="$outbound"
        fi
        printf '%s' "$live_outbound" | hx_outbounds_file > "$tmpcfg"
        if ! jq -e '.outbounds | length == 3' "$tmpcfg" >/dev/null 2>&1; then
            rm -f "$tmpcfg" "$tmpextra"; APPLY_OUT="Некорректный outbound JSON"; return 1
        fi
    fi

    test_rc=1
    if [ "$mode" = "auto" ]; then
        hx_test_outbounds "$tmpcfg" "$tmpextra" && test_rc=0
    else
        hx_test_outbounds "$tmpcfg" && test_rc=0
    fi
    if [ "$test_rc" != "0" ]; then
        rm -f "$tmpcfg" "$tmpextra"
        APPLY_OUT="Проверка Xray не пройдена: $HX_TEST_OUT"
        hx_log "apply test failed server=$id mode=$mode"
        return 1
    fi

    ts=$(date '+%Y%m%d-%H%M%S')
    backup="$HX_BACKUPS/04_outbounds.$ts.json"
    backup_extra="$HX_BACKUPS/07_hx_auto.$ts.json"
    cp -p "$HX_OUTBOUNDS" "$backup" 2>/dev/null || true
    had_extra=0
    if [ -f "$HX_AUTO_CFG" ]; then
        had_extra=1
        cp -p "$HX_AUTO_CFG" "$backup_extra" 2>/dev/null || true
    fi
    # keep the 12 newest backups for both files
    ls -1t "$HX_BACKUPS"/04_outbounds.*.json 2>/dev/null | tail -n +13 | while IFS= read -r old; do rm -f "$old"; done
    ls -1t "$HX_BACKUPS"/07_hx_auto.*.json 2>/dev/null | tail -n +13 | while IFS= read -r old; do rm -f "$old"; done

    was_running=0
    hx_xray_running && was_running=1

    newf="$HX_XRAY_CFG/.04_outbounds.new.$$"
    newextra="$HX_XRAY_CFG/.07_hx_auto.new.$$"
    rm -f "$newf" "$newextra"
    if ! cp "$tmpcfg" "$newf" || ! chmod 644 "$newf"; then
        rm -f "$tmpcfg" "$tmpextra" "$newf" "$newextra"
        APPLY_OUT="Не удалось записать outbounds"; return 1
    fi
    if [ "$mode" = "auto" ]; then
        if ! cp "$tmpextra" "$newextra" || ! chmod 644 "$newextra"; then
            rm -f "$tmpcfg" "$tmpextra" "$newf" "$newextra"
            APPLY_OUT="Не удалось записать авто-конфиг"; return 1
        fi
    fi
    rm -f "$tmpcfg" "$tmpextra"

    mv "$newf" "$HX_OUTBOUNDS"
    if [ "$mode" = "auto" ]; then
        mv "$newextra" "$HX_AUTO_CFG"
    else
        rm -f "$HX_AUTO_CFG"
    fi

    if [ "$was_running" = "1" ]; then
        if ! hx_xkeen_action restart; then
            hx_log "apply restart failed server=$id mode=$mode, rolling back"
            if [ -f "$backup" ]; then
                cp -p "$backup" "$HX_XRAY_CFG/.04_rollback.$$" && chmod 644 "$HX_XRAY_CFG/.04_rollback.$$" \
                    && mv "$HX_XRAY_CFG/.04_rollback.$$" "$HX_OUTBOUNDS"
            fi
            if [ "$had_extra" = "1" ]; then
                if [ -f "$backup_extra" ]; then
                    cp -p "$backup_extra" "$HX_XRAY_CFG/.07_rollback.$$" && chmod 644 "$HX_XRAY_CFG/.07_rollback.$$" \
                        && mv "$HX_XRAY_CFG/.07_rollback.$$" "$HX_AUTO_CFG"
                fi
            else
                rm -f "$HX_AUTO_CFG"
            fi
            oldout="$XKEEN_OUT"
            hx_xkeen_action restart >/dev/null 2>&1
            APPLY_OUT="XKeen не поднялся с новым сервером, возвращён прежний конфиг. $oldout"
            return 1
        fi
    fi

    subid=$(jq -r --arg id "$id" '[.subscriptions[] | select(.servers[]?.id == $id)][0].id // ""' "$HX_STATE")
    if [ "$mode" = "auto" ]; then
        fp=$(printf '%s' "$built" | sha256sum | cut -d' ' -f1)
    else
        fp=$(printf '%s' "$outbound" | sha256sum | cut -d' ' -f1)
    fi
    jq --arg id "$id" --arg sub "$subid" --argjson ts "$(now_ts)" --arg fp "$fp" --arg mode "$mode" --argjson srv "$srv" \
        '.active_server = $id | .active_sub = $sub | .updated = $ts |
         .applied = {server_id:$id, fingerprint:$fp, ts:$ts, name:$srv.name, host:$srv.host, port:$srv.port, kind:$mode, mode:$mode}' \
        "$HX_STATE" | hx_state_save
    hx_log "applied server=$id mode=$mode running=$was_running${pinned:+ pinned=$pinned}"
    APPLY_OUT=""
    return 0
}

# ---------------------------------------------------------------- pinned IP autosync

hx_sync_active_ip() { # assumes state lock held; reapplies active vless server if DNS A changed
    _sa_active=$(jq -r '.active_server // ""' "$HX_STATE" 2>/dev/null)
    [ -n "$_sa_active" ] || return 0
    _sa_srv=$(jq -c --arg id "$_sa_active" '[.subscriptions[].servers[] | select(.id == $id)][0] // empty' "$HX_STATE" 2>/dev/null)
    [ -n "$_sa_srv" ] || return 0
    hx_is_auto "$_sa_srv" && return 0
    # Do not silently apply pending subscription/descriptor changes from here.
    [ "$(hx_active_stale)" = "false" ] || return 0
    _sa_host=$(printf '%s' "$_sa_srv" | jq -r '.host // ""' 2>/dev/null)
    [ -n "$_sa_host" ] || return 0
    hx_is_ipv4 "$_sa_host" && return 0
    _sa_iface=$(hx_uplink_iface)
    _sa_cur=$(jq -r '.outbounds[0].settings.address // .outbounds[0].settings.vnext[0].address // ""' "$HX_OUTBOUNDS" 2>/dev/null)
    if ! _sa_new=$(hx_resolve_host "$_sa_host" "$_sa_iface" 2>/dev/null) || ! hx_is_ipv4 "$_sa_new"; then
        printf '%s failed\n' "$(now_ts)" > "$HX_RUN/ip-sync.last" 2>/dev/null
        hx_log "ip-sync resolve failed server=$_sa_active"
        return 1
    fi
    if [ "$_sa_new" = "$_sa_cur" ]; then
        printf '%s ok %s\n' "$(now_ts)" "$_sa_new" > "$HX_RUN/ip-sync.last" 2>/dev/null
        return 0
    fi
    _sa_fail="$HX_RUN/ip-sync.fail"
    if [ -f "$_sa_fail" ]; then
        read -r _sa_fts _sa_fip < "$_sa_fail" 2>/dev/null || { _sa_fts=0; _sa_fip=""; }
        case "$_sa_fts" in ''|*[!0-9]*) _sa_fts=0 ;; esac
        _sa_now=$(now_ts)
        if [ "$_sa_fip" = "$_sa_new" ] && [ $((_sa_now - _sa_fts)) -lt 1800 ]; then
            printf '%s failed %s\n' "$_sa_now" "$_sa_new" > "$HX_RUN/ip-sync.last" 2>/dev/null
            return 0
        fi
    fi
    hx_log "ip-sync changed server=$_sa_active old=${_sa_cur:-empty} new=$_sa_new; reapplying"
    if hx_apply_server "$_sa_active"; then
        rm -f "$_sa_fail" 2>/dev/null
        printf '%s ok %s\n' "$(now_ts)" "$_sa_new" > "$HX_RUN/ip-sync.last" 2>/dev/null
        return 0
    fi
    printf '%s %s\n' "$(now_ts)" "$_sa_new" > "$_sa_fail" 2>/dev/null
    printf '%s failed %s\n' "$(now_ts)" "$_sa_new" > "$HX_RUN/ip-sync.last" 2>/dev/null
    _sa_err=$(printf '%s' "${APPLY_OUT:-apply failed}" | tr '\r\n' '  ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-180)
    hx_log "ip-sync reapply failed server=$_sa_active err=$_sa_err"
    return 1
}

# ---------------------------------------------------------------- connectivity probe

hx_probe_server() { # $1 = server id; sets PROBE_JSON
    id="$1"
    srv=$(jq -c --arg id "$id" '[.subscriptions[].servers[] | select(.id == $id)][0] // empty' "$HX_STATE")
    if [ -z "$srv" ]; then PROBE_JSON='{"ok":false,"error":"Сервер не найден"}'; return 1; fi

    is_auto=0
    outbound=""
    built=""
    probe_pin=""
    probe_resolve_fail=0
    if hx_is_auto "$srv"; then
        is_auto=1
        built=$(hx_build_auto_config "$srv" 2>/dev/null) || { PROBE_JSON='{"ok":false,"error":"Не удалось собрать авто-конфиг"}'; return 1; }
        if ! printf '%s' "$built" | hx_auto_valid; then
            PROBE_JSON='{"ok":false,"error":"Некорректный авто-конфиг"}'; return 1
        fi
    else
        probe_host=$(printf '%s' "$srv" | jq -r '.host // ""' 2>/dev/null)
        probe_iface=$(hx_uplink_iface)
        if [ -n "$probe_host" ] && probe_addr=$(hx_resolve_host "$probe_host" "$probe_iface" 2>/dev/null) && [ -n "$probe_addr" ]; then
            probe_pin="$probe_addr"
            outbound=$(hx_build_outbound "$srv" "$probe_addr") || { PROBE_JSON='{"ok":false,"error":"Не удалось собрать outbound"}'; return 1; }
        else
            probe_resolve_fail=1
            outbound=$(hx_build_outbound "$srv") || { PROBE_JSON='{"ok":false,"error":"Не удалось собрать outbound"}'; return 1; }
        fi
    fi
    td=$(mktemp -d /tmp/hxprobe.XXXXXX) || { PROBE_JSON='{"ok":false,"error":"Нет места в /tmp"}'; return 1; }

    # pick a free localhost SOCKS port
    port=""
    for p in 10808 10818 10828 10838 10848 10858; do
        if ! netstat -tuln 2>/dev/null | grep -q ":$p "; then port="$p"; break; fi
    done
    [ -n "$port" ] || { rm -rf "$td"; PROBE_JSON='{"ok":false,"error":"Нет свободного локального порта"}'; return 1; }

    if [ "$is_auto" = "1" ]; then
        printf '%s' "$built" > "$td/auto.json" || {
            rm -rf "$td"; PROBE_JSON='{"ok":false,"error":"Ошибка генерации конфига"}'; return 1
        }
        if ! jq --argjson port "$port" '
            {
                log: {loglevel: "warning"},
                dns: {servers: ["1.1.1.1", "8.8.8.8"]},
                inbounds: [{
                    listen: "127.0.0.1", port: $port, protocol: "socks",
                    settings: {auth: "noauth", udp: false}, tag: "socks-in"
                }],
                outbounds: .outbounds,
                routing: .routing
            }
            + (if .burstObservatory != null then {burstObservatory: .burstObservatory} else {} end)
            + (if .observatory != null then {observatory: .observatory} else {} end)
        ' "$td/auto.json" > "$td/config.json"; then
            rm -rf "$td"; PROBE_JSON='{"ok":false,"error":"Ошибка генерации авто-конфига"}'; return 1
        fi
        rm -f "$td/auto.json"
    else
        jq -n --argjson out "$outbound" --argjson port "$port" '{
            log: {loglevel: "warning"},
            dns: {servers: ["1.1.1.1", "8.8.8.8"]},
            inbounds: [{
                listen: "127.0.0.1", port: $port, protocol: "socks",
                settings: {auth: "noauth", udp: false}, tag: "socks-in"
            }],
            outbounds: [$out, {tag: "direct", protocol: "freedom"}, {tag: "block", protocol: "blackhole"}],
            routing: {
                domainStrategy: "AsIs",
                rules: [
                    {type: "field", ip: ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "::1/128", "fc00::/7", "fe80::/10"], outboundTag: "direct"},
                    {type: "field", network: "tcp,udp", outboundTag: "proxy"}
                ]
            }
        }' > "$td/config.json" || { rm -rf "$td"; PROBE_JSON='{"ok":false,"error":"Ошибка генерации конфига"}'; return 1; }
    fi

    if ! "$HX_XRAY_BIN" run -test -confdir "$td" > "$td/test.log" 2>&1; then
        msg=$(tail -n 4 "$td/test.log" | hx_strip_ansi | tr '\n' ' ' | cut -c1-300)
        rm -rf "$td"
        PROBE_JSON=$(jq -n --arg e "Тест конфига: $msg" '{ok:false, error:$e}')
        _dmsg=$(printf '%s' "$msg" | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-180)
        hx_log "probe failed server=$id detail=test-failed ${_dmsg}"
        return 1
    fi

    "$HX_XRAY_BIN" run -confdir "$td" > "$td/run.log" 2>&1 &
    xpid=$!
    ready=0
    i=0
    while [ "$i" -lt 20 ]; do
        if netstat -tuln 2>/dev/null | grep -q "127.0.0.1:$port "; then ready=1; break; fi
        kill -0 "$xpid" 2>/dev/null || break
        sleep 0.2 2>/dev/null || sleep 1
        i=$((i + 1))
    done

    ok=0; ip=""; loc=""; via=""; err=""
    if [ "$ready" = "1" ]; then
        if [ "$is_auto" = "1" ]; then
            # Auto routing sends some hosts (e.g. ipify) direct, so probe a
            # non-direct target through the balancer.
            tr=$(curl -sS --socks5-hostname "127.0.0.1:$port" --connect-timeout 8 --max-time 25 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
            ip=$(printf '%s\n' "$tr" | sed -n 's/^ip=//p' | head -n 1 | tr -d '\r\n ')
            loc=$(printf '%s\n' "$tr" | sed -n 's/^loc=//p' | head -n 1 | tr -cd 'A-Z')
            case "$ip" in
                *[!0-9a-fA-F.:]*|'') ip="" ;;
            esac
            if [ -n "$ip" ]; then
                ok=1; via="cloudflare.com/cdn-cgi/trace"
            else
                ip=$(curl -sS --socks5-hostname "127.0.0.1:$port" --connect-timeout 8 --max-time 20 https://ifconfig.co/ip 2>/dev/null | tr -d '\r\n ')
                case "$ip" in
                    *[!0-9a-fA-F.:]*|'') ip="" ;;
                esac
                if [ -n "$ip" ]; then ok=1; via="ifconfig.co/ip"; loc=""; fi
            fi
        else
            ip=$(curl -sS --socks5-hostname "127.0.0.1:$port" --connect-timeout 6 --max-time 15 https://api.ipify.org 2>"$td/curl.err" | tr -d '\r\n ')
            case "$ip" in
                *[!0-9a-fA-F.:]*|'') ip="" ;;
            esac
            if [ -n "$ip" ]; then
                ok=1; via="api.ipify.org"
                loc=$(curl -sS --socks5-hostname "127.0.0.1:$port" --connect-timeout 5 --max-time 10 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^loc=//p' | head -n 1 | tr -cd 'A-Z')
            else
                tr=$(curl -sS --socks5-hostname "127.0.0.1:$port" --connect-timeout 6 --max-time 15 https://www.cloudflare.com/cdn-cgi/trace 2>"$td/curl2.err")
                ip=$(printf '%s\n' "$tr" | sed -n 's/^ip=//p' | head -n 1 | tr -d '\r\n ')
                case "$ip" in
                    *[!0-9a-fA-F.:]*|'') ip="" ;;
                esac
                loc=$(printf '%s\n' "$tr" | sed -n 's/^loc=//p' | head -n 1 | tr -cd 'A-Z')
                if [ -n "$ip" ]; then ok=1; via="cloudflare.com/cdn-cgi/trace"; fi
            fi
        fi
    else
        err="Временный Xray не запустился"
    fi

    kill "$xpid" 2>/dev/null
    sleep 0.2 2>/dev/null
    kill -9 "$xpid" 2>/dev/null
    wait "$xpid" 2>/dev/null

    detail=""
    if [ "$ok" = "0" ]; then
        if [ -z "$err" ]; then
            err="Нет ответа через SOCKS-туннель"
            lmsg=$(grep -iE 'error|fail|timeout|refused|unreachable|no such host|lookup|dial' "$td/run.log" 2>/dev/null | tail -n 2 | hx_strip_ansi | tr '\n' ' ' | cut -c1-200)
            cerr=$(cat "$td/curl.err" "$td/curl2.err" 2>/dev/null | grep -iE 'curl:|error|fail|timeout|refused|unreachable|resolve' | tail -n 1 | hx_strip_ansi | tr '\n' ' ' | cut -c1-180)
            detail="$lmsg"
            [ -n "$cerr" ] && detail="${detail:+$detail; }$cerr"
            _dshow=$(printf '%s' "$detail" | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-260)
            [ -n "$_dshow" ] && err="$err ($_dshow)"
        else
            detail=$(tail -n 1 "$td/run.log" 2>/dev/null | hx_strip_ansi | tr '\n' ' ' | cut -c1-180)
        fi
    fi
    rm -rf "$td"

    if [ "$ok" = "1" ]; then
        PROBE_JSON=$(jq -n --arg ip "$ip" --arg loc "$loc" --arg via "$via" --argjson ts "$(now_ts)" \
            '{ok:true, ip:$ip, loc:$loc, via:$via, ts:$ts}')
        hx_log "probe ok server=$id ip=$ip"
        return 0
    else
        PROBE_JSON=$(jq -n --arg e "$err" --argjson ts "$(now_ts)" '{ok:false, error:$e, ts:$ts}')
        _diag=""
        [ "$probe_resolve_fail" = "1" ] && _diag="resolve-failed"
        [ -n "$probe_pin" ] && _diag="${_diag:+$_diag }addr=$probe_pin"
        _derr=$(printf '%s' "${detail:-$err}" | hx_strip_ansi | tr '\r\n' '  ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-220)
        [ -n "$_derr" ] && _diag="${_diag:+$_diag }detail=$_derr"
        hx_log "probe failed server=$id${_diag:+ $_diag}"
        return 1
    fi
}

# ---------------------------------------------------------------- tunnel speedtest

hx_speed_dl_once() { # $1 port $2 bytes $3 errfile [$4 max_time=25] -> echoes "bytes_per_sec bytes"
    _sd_port="$1"; _sd_req="$2"; _sd_err="$3"; _sd_to="${4:-25}"
    _sd_tmp_err="${_sd_err}.try"
    : > "$_sd_err"
    for _sd_url in \
        "https://speed.cloudflare.com/__down?bytes=$_sd_req" \
        "https://httpbin.org/bytes/$_sd_req" \
        "https://speedtest.selectel.ru/10MB"; do
        _sd_out=$(curl -sS --socks5-hostname "127.0.0.1:$_sd_port" \
            --connect-timeout 8 --max-time "$_sd_to" -o /dev/null \
            -w '%{http_code} %{size_download} %{speed_download}' \
            "$_sd_url" 2>"$_sd_tmp_err")
        _sd_rc=$?
        _sd_http=$(printf '%s' "$_sd_out" | awk '{print $1}')
        _sd_got=$(printf '%s' "$_sd_out" | awk '{print $2}')
        _sd_spd=$(printf '%s' "$_sd_out" | awk '{print $3}')
        if [ "$_sd_rc" = "0" ] && [ "$_sd_http" = "200" ]; then
            _sd_ok=$(awk -v g="$_sd_got" -v r="$_sd_req" -v s="$_sd_spd" 'BEGIN { if (g+0 >= r*0.9 && s+0 > 0) print 1; else print 0 }')
            if [ "$_sd_ok" = "1" ]; then
                : > "$_sd_err"
                rm -f "$_sd_tmp_err"
                awk -v s="$_sd_spd" -v g="$_sd_got" 'BEGIN { printf "%.0f %.0f", s+0, g+0 }'
                return 0
            fi
            echo "HTTP $_sd_http, short download" > "$_sd_err"
        elif [ -n "$_sd_http" ] && [ "$_sd_http" != "000" ]; then
            echo "HTTP $_sd_http" > "$_sd_err"
        else
            tail -n 1 "$_sd_tmp_err" 2>/dev/null > "$_sd_err"
            [ -s "$_sd_err" ] || echo "curl exit $_sd_rc" > "$_sd_err"
        fi
    done
    rm -f "$_sd_tmp_err"
    return 1
}

hx_speed_ul_once() { # $1 port $2 file $3 errfile -> echoes "bytes_per_sec bytes"
    _su_port="$1"; _su_file="$2"; _su_err="$3"
    _su_req=$(wc -c < "$_su_file" 2>/dev/null | awk '{print $1}')
    case "$_su_req" in ''|*[!0-9]*) return 1 ;; esac
    _su_tmp_err="${_su_err}.try"
    : > "$_su_err"
    for _su_url in \
        "https://speed.cloudflare.com/__up" \
        "https://httpbin.org/post"; do
        _su_out=$(curl -sS --socks5-hostname "127.0.0.1:$_su_port" \
            --connect-timeout 8 --max-time 25 -X POST \
            -H 'Expect:' -H 'Content-Type: application/octet-stream' \
            --data-binary @"$_su_file" -o /dev/null \
            -w '%{http_code} %{size_upload} %{speed_upload}' \
            "$_su_url" 2>"$_su_tmp_err")
        _su_rc=$?
        _su_http=$(printf '%s' "$_su_out" | awk '{print $1}')
        _su_got=$(printf '%s' "$_su_out" | awk '{print $2}')
        _su_spd=$(printf '%s' "$_su_out" | awk '{print $3}')
        if [ "$_su_rc" = "0" ] && [ "$_su_http" = "200" ]; then
            _su_ok=$(awk -v g="$_su_got" -v r="$_su_req" -v s="$_su_spd" 'BEGIN { if (g+0 >= r*0.9 && s+0 > 0) print 1; else print 0 }')
            if [ "$_su_ok" = "1" ]; then
                : > "$_su_err"
                rm -f "$_su_tmp_err"
                awk -v s="$_su_spd" -v g="$_su_got" 'BEGIN { printf "%.0f %.0f", s+0, g+0 }'
                return 0
            fi
            echo "HTTP $_su_http, short upload" > "$_su_err"
        elif [ -n "$_su_http" ] && [ "$_su_http" != "000" ]; then
            echo "HTTP $_su_http" > "$_su_err"
        else
            tail -n 1 "$_su_tmp_err" 2>/dev/null > "$_su_err"
            [ -s "$_su_err" ] || echo "curl exit $_su_rc" > "$_su_err"
        fi
    done
    rm -f "$_su_tmp_err"
    return 1
}

hx_speed_err_detail() { # $1 errfile -> sanitized short line
    tail -n 1 "$1" 2>/dev/null | hx_strip_ansi | tr '\r\n' '  ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-160
}

hx_speed_cleanup() { # $1 temp dir [$2 pid]
    if [ -n "${2:-}" ]; then
        kill "$2" 2>/dev/null
        sleep 0.2 2>/dev/null
        kill -9 "$2" 2>/dev/null
        wait "$2" 2>/dev/null
    fi
    [ -n "${1:-}" ] && rm -rf "$1"
}

hx_speed_lock_acquire() { # nonblocking-ish speedtest lock (stale 180s)
    _sl="$HX_RUN/speedtest.lock"
    if mkdir "$_sl" 2>/dev/null; then
        now_ts > "$_sl/ts" 2>/dev/null
        return 0
    fi
    _sts=$(cat "$_sl/ts" 2>/dev/null || echo 0)
    case "$_sts" in ''|*[!0-9]*) _sts=0 ;; esac
    _snow=$(now_ts)
    if [ $((_snow - _sts)) -gt 180 ] 2>/dev/null; then
        rm -rf "$_sl" 2>/dev/null
        if mkdir "$_sl" 2>/dev/null; then
            now_ts > "$_sl/ts" 2>/dev/null
            return 0
        fi
    fi
    return 1
}

hx_speed_lock_release() {
    rm -rf "$HX_RUN/speedtest.lock" 2>/dev/null
}

hx_speedtest_server() { # $1 = server id [$2 = manual|auto]; sets SPEED_JSON
    id="$1"
    st_mode="${2:-manual}"
    srv=$(jq -c --arg id "$id" '[.subscriptions[].servers[] | select(.id == $id)][0] // empty' "$HX_STATE")
    if [ -z "$srv" ]; then SPEED_JSON='{"ok":false,"error":"Сервер не найден"}'; return 1; fi

    is_auto=0
    built=""
    outbound=""
    if hx_is_auto "$srv"; then
        is_auto=1
        built=$(hx_build_auto_config "$srv" 2>/dev/null) || { SPEED_JSON='{"ok":false,"error":"Не удалось собрать авто-конфиг"}'; return 1; }
        if ! printf '%s' "$built" | hx_auto_valid; then
            SPEED_JSON='{"ok":false,"error":"Некорректный авто-конфиг"}'; return 1
        fi
    else
        st_host=$(printf '%s' "$srv" | jq -r '.host // ""' 2>/dev/null)
        st_iface=$(hx_uplink_iface)
        if [ -n "$st_host" ] && st_addr=$(hx_resolve_host "$st_host" "$st_iface" 2>/dev/null) && [ -n "$st_addr" ]; then
            outbound=$(hx_build_outbound "$srv" "$st_addr") || { SPEED_JSON='{"ok":false,"error":"Не удалось собрать outbound"}'; return 1; }
        else
            outbound=$(hx_build_outbound "$srv") || { SPEED_JSON='{"ok":false,"error":"Не удалось собрать outbound"}'; return 1; }
        fi
    fi

    td=$(mktemp -d /tmp/hxspeed.XXXXXX) || { SPEED_JSON='{"ok":false,"error":"Нет места в /tmp"}'; return 1; }
    port=""
    for p in 10968 10978 10988 10998 11008 11018; do
        if ! netstat -tuln 2>/dev/null | grep -q ":$p "; then port="$p"; break; fi
    done
    if [ -z "$port" ]; then
        rm -rf "$td"; SPEED_JSON='{"ok":false,"error":"Нет свободного локального порта"}'; return 1
    fi

    if [ "$is_auto" = "1" ]; then
        printf '%s' "$built" > "$td/auto.json" || {
            rm -rf "$td"; SPEED_JSON='{"ok":false,"error":"Ошибка генерации конфига"}'; return 1
        }
        if ! jq --argjson port "$port" '
            {
                log: {loglevel: "warning"},
                dns: {servers: ["1.1.1.1", "8.8.8.8"]},
                inbounds: [{
                    listen: "127.0.0.1", port: $port, protocol: "socks",
                    settings: {auth: "noauth", udp: false}, tag: "socks-in"
                }],
                outbounds: .outbounds,
                routing: .routing
            }
            + (if .burstObservatory != null then {burstObservatory: .burstObservatory} else {} end)
            + (if .observatory != null then {observatory: .observatory} else {} end)
        ' "$td/auto.json" > "$td/config.json"; then
            rm -rf "$td"; SPEED_JSON='{"ok":false,"error":"Ошибка генерации авто-конфига"}'; return 1
        fi
        _bal=$(jq -r '(.routing.balancers // [])[0].tag // ""' "$td/config.json" 2>/dev/null)
        if [ -n "$_bal" ]; then
            if jq --arg bal "$_bal" '
                .routing = ((.routing // {}) + {
                    rules: ([{type: "field", domain: ["speed.cloudflare.com", "httpbin.org", "speedtest.selectel.ru"], balancerTag: $bal}] +
                        ((.routing.rules // []) | if type == "array" then . else [] end))
                })
            ' "$td/config.json" > "$td/config2.json"; then
                mv "$td/config2.json" "$td/config.json"
            else
                rm -f "$td/config2.json" "$td/auto.json"
                rm -rf "$td"; SPEED_JSON='{"ok":false,"error":"Ошибка генерации авто-конфига"}'; return 1
            fi
        fi
        rm -f "$td/auto.json"
    else
        jq -n --argjson out "$outbound" --argjson port "$port" '{
            log: {loglevel: "warning"},
            dns: {servers: ["1.1.1.1", "8.8.8.8"]},
            inbounds: [{
                listen: "127.0.0.1", port: $port, protocol: "socks",
                settings: {auth: "noauth", udp: false}, tag: "socks-in"
            }],
            outbounds: [$out, {tag: "direct", protocol: "freedom"}, {tag: "block", protocol: "blackhole"}],
            routing: {
                domainStrategy: "AsIs",
                rules: [
                    {type: "field", ip: ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "::1/128", "fc00::/7", "fe80::/10"], outboundTag: "direct"},
                    {type: "field", network: "tcp,udp", outboundTag: "proxy"}
                ]
            }
        }' > "$td/config.json" || { rm -rf "$td"; SPEED_JSON='{"ok":false,"error":"Ошибка генерации конфига"}'; return 1; }
    fi

    if ! "$HX_XRAY_BIN" run -test -confdir "$td" > "$td/test.log" 2>&1; then
        _msg=$(tail -n 4 "$td/test.log" | hx_strip_ansi | tr '\n' ' ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-240)
        rm -rf "$td"
        SPEED_JSON=$(jq -n --arg e "Тест конфига: $_msg" '{ok:false, error:$e}')
        hx_log "speedtest failed server=$id detail=test-failed"
        return 1
    fi

    "$HX_XRAY_BIN" run -confdir "$td" > "$td/run.log" 2>&1 &
    xpid=$!
    ready=0
    i=0
    while [ "$i" -lt 20 ]; do
        if netstat -tuln 2>/dev/null | grep -q "127.0.0.1:$port "; then ready=1; break; fi
        kill -0 "$xpid" 2>/dev/null || break
        sleep 0.2 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    if [ "$ready" != "1" ]; then
        hx_speed_cleanup "$td" "$xpid"
        SPEED_JSON='{"ok":false,"error":"Временный Xray не запустился"}'
        hx_log "speedtest failed server=$id detail=temp-xray-failed"
        return 1
    fi

    if [ "$st_mode" = "auto" ]; then _dl_req=2000000; _dl_to=40; else _dl_req=1500000; _dl_to=25; fi
    if ! _dl1=$(hx_speed_dl_once "$port" "$_dl_req" "$td/dl1.err" "$_dl_to"); then
        _detail=$(hx_speed_err_detail "$td/dl1.err")
        hx_speed_cleanup "$td" "$xpid"
        SPEED_JSON=$(jq -n --arg e "Не удалось скачать тестовый файл через туннель${_detail:+: $_detail}" '{ok:false,error:$e}')
        hx_log "speedtest failed server=$id detail=download-failed"
        return 1
    fi
    set -- $_dl1; _down_bps=$1; _down_bytes=$2
    if [ "$st_mode" != "auto" ] && awk -v s="$_down_bps" 'BEGIN { exit !(s >= 1000000) }'; then
        if _dl2=$(hx_speed_dl_once "$port" 8000000 "$td/dl2.err"); then
            set -- $_dl2; _down_bps=$1; _down_bytes=$2
        fi
    fi

    if [ "$st_mode" = "auto" ]; then _ul_count=512; else _ul_count=1024; fi
    if ! dd if=/dev/zero of="$td/up1.bin" bs=1024 count="$_ul_count" 2>/dev/null || [ ! -s "$td/up1.bin" ]; then
        hx_speed_cleanup "$td" "$xpid"
        SPEED_JSON='{"ok":false,"error":"Не удалось подготовить тестовый файл"}'
        hx_log "speedtest failed server=$id detail=temp-file-failed"
        return 1
    fi
    if ! _ul1=$(hx_speed_ul_once "$port" "$td/up1.bin" "$td/ul1.err"); then
        _detail=$(hx_speed_err_detail "$td/ul1.err")
        hx_speed_cleanup "$td" "$xpid"
        SPEED_JSON=$(jq -n --arg e "Не удалось отправить тестовый файл через туннель${_detail:+: $_detail}" '{ok:false,error:$e}')
        hx_log "speedtest failed server=$id detail=upload-failed"
        return 1
    fi
    set -- $_ul1; _up_bps=$1; _up_bytes=$2
    if [ "$st_mode" != "auto" ] && awk -v s="$_up_bps" 'BEGIN { exit !(s >= 800000) }'; then
        if dd if=/dev/zero of="$td/up4.bin" bs=1024 count=4096 2>/dev/null && [ -s "$td/up4.bin" ]; then
            if _ul2=$(hx_speed_ul_once "$port" "$td/up4.bin" "$td/ul2.err"); then
                set -- $_ul2; _up_bps=$1; _up_bytes=$2
            fi
        fi
    fi

    hx_speed_cleanup "$td" "$xpid"
    _down_mbps=$(awk -v b="$_down_bps" 'BEGIN { printf "%.2f", b * 8 / 1000000 }')
    _up_mbps=$(awk -v b="$_up_bps" 'BEGIN { printf "%.2f", b * 8 / 1000000 }')
    SPEED_JSON=$(jq -n --arg id "$id" --argjson down "$_down_mbps" --argjson up "$_up_mbps" \
        --argjson db "$_down_bytes" --argjson ub "$_up_bytes" --argjson ts "$(now_ts)" \
        '{ok:true, id:$id, down_mbps:$down, up_mbps:$up, down_bytes:$db, up_bytes:$ub, ts:$ts}')
    hx_log "speedtest ok server=$id down=${_down_mbps}Mbps up=${_up_mbps}Mbps"
    return 0
}

# ---------------------------------------------------------------- auto-select

hx_auto_select_run() { # [$1 = schedule|failover] auto speedtest participating servers and apply fastest; 0 done, 1 deferred
    _as_mode="${1:-schedule}"
    _as_enabled=$(jq -r '.auto_select.enabled // false' "$HX_STATE" 2>/dev/null)
    [ "$_as_enabled" = "true" ] || return 0
    _as_now=$(now_ts)
    _as_req=$(jq -r '.auto_select.run_requested // 0' "$HX_STATE" 2>/dev/null)
    case "$_as_req" in ''|*[!0-9]*) _as_req=0 ;; esac
    _as_last=$(jq -r '.auto_select.last_run // 0' "$HX_STATE" 2>/dev/null)
    case "$_as_last" in ''|*[!0-9]*) _as_last=0 ;; esac
    if [ "$_as_mode" != "failover" ] && [ "$_as_req" = "0" ] && [ $((_as_now - _as_last)) -lt 10800 ]; then
        return 0
    fi
    if [ "$_as_mode" = "failover" ]; then
        _as_trigger="failover"
    elif [ "$_as_req" -gt 0 ] 2>/dev/null; then
        _as_trigger="manual"
    else
        _as_trigger="schedule"
    fi

    _as_ex=$(jq -c '.auto_select.exclude // []' "$HX_STATE" 2>/dev/null)
    _as_ids=$(jq -r --argjson ex "$_as_ex" '.subscriptions[].servers[] | select(.id as $id | ($ex | index($id)) == null) | .id' "$HX_STATE" 2>/dev/null)
    _as_total=$(printf '%s\n' "$_as_ids" | grep -c . 2>/dev/null)
    [ -n "$_as_total" ] || _as_total=0
    _as_start_req="$_as_req"
    _as_res="$HX_RUN/auto-select.res.$$.json"
    if ! printf '{}' > "$_as_res" 2>/dev/null; then
        hx_log "auto-select failed: temp file"
        return 1
    fi
    chmod 600 "$_as_res" 2>/dev/null

    if [ "$_as_total" -eq 0 ]; then
        if hx_lock; then
            jq --argjson ts "$_as_now" --argjson sreq "$_as_start_req" --arg trig "$_as_trigger" '
                .auto_select = ((.auto_select // {}) + {
                    last_run: $ts, last_trigger: $trig, last_winner: "", last_winner_name: "",
                    last_decision: "no-candidates", last_error: "",
                    run_requested: (if ((.auto_select.run_requested // 0) > 0 and (.auto_select.run_requested // 0) != $sreq) then .auto_select.run_requested else 0 end)
                })' "$HX_STATE" | hx_state_save
            hx_unlock
        fi
        rm -f "$_as_res" "$HX_RUN/auto-select.progress"
        hx_log "auto-select no-candidates"
        return 0
    fi

    _as_done=0
    for _as_sid in $_as_ids; do
        if [ "$(jq -r '.auto_select.enabled // false' "$HX_STATE" 2>/dev/null)" != "true" ]; then
            rm -f "$_as_res" "$HX_RUN/auto-select.progress"
            hx_log "auto-select cancelled"
            return 0
        fi
        _as_sname=$(jq -r --arg id "$_as_sid" '[.subscriptions[].servers[] | select(.id == $id)][0].name // $id' "$HX_STATE" 2>/dev/null)
        _as_prog=$(jq -n --argjson done "$_as_done" --argjson total "$_as_total" --arg id "$_as_sid" --arg name "$_as_sname" --argjson started "$_as_now" \
            '{running:true, done:$done, total:$total, id:$id, name:$name, started:$started}')
        printf '%s' "$_as_prog" > "$HX_RUN/.auto-progress.$$" 2>/dev/null \
            && mv "$HX_RUN/.auto-progress.$$" "$HX_RUN/auto-select.progress" 2>/dev/null
        if [ -d "$HX_RUN/auto-select.lock" ]; then
            now_ts > "$HX_RUN/auto-select.lock/ts" 2>/dev/null
        fi
        if ! hx_speed_lock_acquire; then
            rm -f "$_as_res" "$HX_RUN/auto-select.progress"
            hx_log "auto-select deferred: speedtest busy"
            return 1
        fi
        hx_speedtest_server "$_as_sid" auto
        _as_rc=$?
        hx_speed_lock_release
        if [ "$_as_rc" = "0" ] && printf '%s' "$SPEED_JSON" | jq -e '.ok == true' >/dev/null 2>&1; then
            _as_r=$(printf '%s' "$SPEED_JSON" | jq -c '{ok:true, down_mbps:(.down_mbps // 0), up_mbps:(.up_mbps // 0), down_bytes:(.down_bytes // 0), up_bytes:(.up_bytes // 0), ts:(.ts // 0)}')
        else
            _as_e=$(printf '%s' "$SPEED_JSON" | jq -r '.error // "ошибка теста"' 2>/dev/null | tr '\r\n' '  ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-160)
            [ -n "$_as_e" ] || _as_e="ошибка теста"
            _as_r=$(jq -cn --arg e "$_as_e" --argjson ts "$(now_ts)" '{ok:false, down_mbps:0, up_mbps:0, down_bytes:0, up_bytes:0, ts:$ts, error:$e}')
        fi
        if jq --arg id "$_as_sid" --argjson r "$_as_r" '. + {($id): $r}' "$_as_res" > "$_as_res.2" 2>/dev/null; then
            mv "$_as_res.2" "$_as_res"
        else
            rm -f "$_as_res.2"
        fi
        _as_done=$((_as_done + 1))
    done

    _as_best=$(jq -r '
        to_entries | map(select(.value.ok == true)) |
        sort_by(-(.value.down_mbps // 0), -(.value.up_mbps // 0), .key) |
        if length > 0 then .[0].key else "" end
    ' "$_as_res" 2>/dev/null)
    _as_active=$(jq -r '.active_server // ""' "$HX_STATE" 2>/dev/null)
    _as_wname=""
    if [ -n "$_as_best" ]; then
        _as_wname=$(jq -r --arg id "$_as_best" '[.subscriptions[].servers[] | select(.id == $id)][0].name // $id' "$HX_STATE" 2>/dev/null)
    fi
    _as_action=""
    _as_error=""
    if [ -z "$_as_best" ]; then
        _as_action="no-working"
        _as_error="Ни одно соединение не прошло тест"
    elif [ "$_as_best" = "$_as_active" ]; then
        _as_action="kept"
    else
        _as_switch=1
        if [ -n "$_as_active" ] && jq -e --arg id "$_as_active" '.[$id].ok == true' "$_as_res" >/dev/null 2>&1; then
            _as_wd=$(jq -r --arg id "$_as_best" '.[$id].down_mbps // 0' "$_as_res")
            _as_ad=$(jq -r --arg id "$_as_active" '.[$id].down_mbps // 0' "$_as_res")
            if awk -v w="$_as_wd" -v a="$_as_ad" 'BEGIN { exit !(w >= a * 1.15 && w >= a + 1.0) }'; then
                _as_switch=1
            else
                _as_switch=0
                _as_action="best-kept"
            fi
        fi
        [ "$_as_switch" = "1" ] && _as_action="switch"
    fi

    _as_now2=$(now_ts)
    _as_applied=0
    if ! hx_lock; then
        rm -f "$_as_res" "$HX_RUN/auto-select.progress"
        hx_log "auto-select failed: state lock timeout"
        return 1
    fi
    if [ "$(jq -r '.auto_select.enabled // false' "$HX_STATE" 2>/dev/null)" != "true" ]; then
        _as_action="cancelled"
        _as_error=""
    elif [ "$_as_action" = "switch" ]; then
        if hx_apply_server "$_as_best"; then
            _as_action="switched"
            _as_applied="$_as_now2"
        else
            _as_action="apply-failed"
            _as_error=$(printf '%s' "${APPLY_OUT:-ошибка применения}" | tr '\r\n' '  ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-180)
            [ -n "$_as_error" ] || _as_error="ошибка применения"
        fi
    fi
    _as_res_json=$(cat "$_as_res" 2>/dev/null)
    [ -n "$_as_res_json" ] || _as_res_json='{}'
    jq --argjson res "$_as_res_json" --argjson ts "$_as_now" \
       --arg winner "$_as_best" --arg wname "$_as_wname" \
       --arg decision "$_as_action" --arg err "$_as_error" --arg trig "$_as_trigger" \
       --argjson applied "$_as_applied" --argjson sreq "$_as_start_req" '
       .auto_select = ((.auto_select // {}) + {
         results: ((.auto_select.results // {}) + $res),
         last_run: $ts,
         last_trigger: $trig,
         last_winner: $winner,
         last_winner_name: $wname,
         last_applied: (if $applied > 0 then $applied else (.auto_select.last_applied // 0) end),
         last_decision: $decision,
         last_error: $err,
         run_requested: (if ((.auto_select.run_requested // 0) > 0 and (.auto_select.run_requested // 0) != $sreq) then .auto_select.run_requested else 0 end)
       })' "$HX_STATE" | hx_state_save || true
    hx_unlock
    rm -f "$_as_res" "$_as_res.2" "$HX_RUN/auto-select.progress" "$HX_RUN/.auto-progress.$$"
    hx_log "auto-select done trigger=$_as_trigger decision=$_as_action winner=$_as_best"
    return 0
}

# ---------------------------------------------------------------- availability watchdog

HX_HEALTH_FILE="${HX_HEALTH_FILE:-$HX_RUN/health.json}"
HX_HEALTH_SOCKS_PORT="${HX_HEALTH_SOCKS_PORT:-1182}"
HX_HEALTH_INTERVAL="${HX_HEALTH_INTERVAL:-30}"
HX_HEALTH_FAILOVER_COOLDOWN="${HX_HEALTH_FAILOVER_COOLDOWN:-60}"
HX_HEALTH_NOWORK_BACKOFF="${HX_HEALTH_NOWORK_BACKOFF:-300}"

hx_health_write() { # $1 now $2 enabled $3 ok(true|false|null) $4 latency_ms|null $5 error $6 local $7 fail_count $8 failover_ts $9 active
    _hw_tmp="$HX_HEALTH_FILE.$$"
    umask 077
    if jq -cn \
        --argjson now "$1" --argjson enabled "$2" --argjson ok "$3" \
        --argjson lat "$4" --arg err "$5" --argjson local "$6" \
        --argjson fail "$7" --argjson fts "$8" --arg active "$9" \
        '{enabled:$enabled, ok:$ok, ts:$now, latency_ms:$lat, error:$err,
          local:$local, fail_count:$fail, failover_ts:$fts, active:$active}' \
        > "$_hw_tmp" 2>/dev/null; then
        mv "$_hw_tmp" "$HX_HEALTH_FILE" 2>/dev/null || rm -f "$_hw_tmp" 2>/dev/null
    else
        rm -f "$_hw_tmp" 2>/dev/null
    fi
}

hx_health_ping() { # sets HEALTH_OK (0|1), HEALTH_LATENCY_MS, HEALTH_ERR
    HEALTH_OK=0; HEALTH_LATENCY_MS=0; HEALTH_ERR=""
    _hp_err="$HX_RUN/.health.err.$$"
    _hp_out=$(curl -sS --fail --socks5-hostname "127.0.0.1:$HX_HEALTH_SOCKS_PORT" \
        --connect-timeout 3 --max-time 5 -o /dev/null \
        -w '%{http_code} %{time_total}' \
        "https://www.cloudflare.com/cdn-cgi/trace" 2>"$_hp_err")
    _hp_rc=$?
    if [ "$_hp_rc" = "0" ]; then
        _hp_code=$(printf '%s' "$_hp_out" | awk '{print $1}')
        _hp_t=$(printf '%s' "$_hp_out" | awk '{print $2}')
        if [ "$_hp_code" = "200" ]; then
            HEALTH_OK=1
            HEALTH_LATENCY_MS=$(awk -v t="$_hp_t" 'BEGIN { printf "%.0f", t * 1000 }')
        else
            HEALTH_ERR="HTTP ${_hp_code:-?}"
        fi
    else
        _hp_detail=$(hx_speed_err_detail "$_hp_err")
        HEALTH_ERR="${_hp_detail:-Нет ответа через туннель}"
    fi
    rm -f "$_hp_err" 2>/dev/null
}

hx_health_start_failover() { # spawn background failover speedtest worker (overridable in tests)
    ( /opt/etc/hrenvpn-xray/auto-select.sh failover >/dev/null 2>&1 & )
}

hx_health_tick() { # one availability check; starts failover speedtest when active is unavailable
    _ht_now=$(now_ts)
    _ht_active=$(jq -r '.active_server // ""' "$HX_STATE" 2>/dev/null)
    _ht_enabled=$(jq -r '.auto_select.enabled // false' "$HX_STATE" 2>/dev/null)
    _ht_prev_ok=""
    _ht_prev_fail=0
    _ht_prev_failover=0
    if [ -f "$HX_HEALTH_FILE" ]; then
        _ht_prev=$(cat "$HX_HEALTH_FILE" 2>/dev/null)
        if printf '%s' "$_ht_prev" | jq -e 'type == "object"' >/dev/null 2>&1; then
            _ht_prev_ok=$(printf '%s' "$_ht_prev" | jq -r 'if .ok == true then "true" elif .ok == false then "false" else "" end' 2>/dev/null)
            _ht_prev_fail=$(printf '%s' "$_ht_prev" | jq -r '.fail_count // 0' 2>/dev/null)
            _ht_prev_failover=$(printf '%s' "$_ht_prev" | jq -r '.failover_ts // 0' 2>/dev/null)
        fi
    fi
    case "$_ht_prev_fail" in ''|*[!0-9]*) _ht_prev_fail=0 ;; esac
    case "$_ht_prev_failover" in ''|*[!0-9]*) _ht_prev_failover=0 ;; esac

    if [ "$_ht_enabled" != "true" ]; then
        hx_health_write "$_ht_now" false null null "" false 0 "$_ht_prev_failover" "$_ht_active" || true
        return 0
    fi

    if ! hx_port_listening "$HX_HEALTH_SOCKS_PORT"; then
        _ht_fail=$((_ht_prev_fail + 1))
        if [ "$_ht_prev_ok" != "false" ]; then
            hx_log "health check local unavailable: xray socks port not listening"
        fi
        hx_health_write "$_ht_now" true false null "Локальный Xray не запущен" true "$_ht_fail" "$_ht_prev_failover" "$_ht_active" || true
        return 0
    fi

    hx_health_ping
    if [ "$HEALTH_OK" = "1" ]; then
        if [ "$_ht_prev_ok" = "false" ]; then
            hx_log "health check ok active=$_ht_active latency_ms=$HEALTH_LATENCY_MS"
        fi
        hx_health_write "$_ht_now" true true "$HEALTH_LATENCY_MS" "" false 0 "$_ht_prev_failover" "$_ht_active" || true
        return 0
    fi

    _ht_fail=$((_ht_prev_fail + 1))
    if [ "$_ht_prev_ok" != "false" ]; then
        hx_log "health check failed active=$_ht_active fail_count=$_ht_fail"
    fi

    _ht_can=1
    _ht_why=""
    if [ -d "$HX_RUN/auto-select.lock" ]; then
        _ht_lts=$(cat "$HX_RUN/auto-select.lock/ts" 2>/dev/null || echo 0)
        case "$_ht_lts" in ''|*[!0-9]*) _ht_lts=0 ;; esac
        if [ "$_ht_lts" -eq 0 ] || [ $((_ht_now - _ht_lts)) -le 1800 ] 2>/dev/null; then
            _ht_can=0; _ht_why="auto-busy"
        fi
    fi
    if [ "$_ht_can" = "1" ] && [ "$_ht_prev_failover" -gt 0 ] \
        && [ $((_ht_now - _ht_prev_failover)) -lt "$HX_HEALTH_FAILOVER_COOLDOWN" ] 2>/dev/null; then
        _ht_can=0; _ht_why="cooldown"
    fi
    _ht_ldec=$(jq -r '.auto_select.last_decision // ""' "$HX_STATE" 2>/dev/null)
    _ht_lrun=$(jq -r '.auto_select.last_run // 0' "$HX_STATE" 2>/dev/null)
    case "$_ht_lrun" in ''|*[!0-9]*) _ht_lrun=0 ;; esac
    if [ "$_ht_can" = "1" ] && [ "$_ht_ldec" = "no-working" ] \
        && [ $((_ht_now - _ht_lrun)) -lt "$HX_HEALTH_NOWORK_BACKOFF" ] 2>/dev/null; then
        _ht_can=0; _ht_why="no-working-backoff"
    fi
    _ht_cand=0
    if [ "$_ht_can" = "1" ]; then
        _ht_ex=$(jq -c '.auto_select.exclude // []' "$HX_STATE" 2>/dev/null)
        [ -n "$_ht_ex" ] || _ht_ex='[]'
        _ht_cand=$(jq -r --argjson ex "$_ht_ex" \
            '[.subscriptions[].servers[] | select(.id as $id | ($ex | index($id)) == null)] | length' \
            "$HX_STATE" 2>/dev/null)
        case "$_ht_cand" in ''|*[!0-9]*) _ht_cand=0 ;; esac
        if [ "$_ht_cand" -le 0 ]; then
            _ht_can=0; _ht_why="no-candidates"
        fi
    fi

    if [ "$_ht_can" = "1" ]; then
        _ht_failover_ts="$_ht_now"
        hx_log "health failover trigger active=$_ht_active candidates=$_ht_cand"
        hx_health_start_failover
    else
        _ht_failover_ts="$_ht_prev_failover"
        if [ "$_ht_fail" -eq 1 ]; then
            hx_log "health failover skipped active=$_ht_active reason=$_ht_why"
        fi
    fi
    hx_health_write "$_ht_now" true false null "$HEALTH_ERR" false "$_ht_fail" "$_ht_failover_ts" "$_ht_active" || true
    return 0
}

# ---------------------------------------------------------------- logs

hx_tail_log() { # $1 file $2 lines
    [ -f "$1" ] || return 0
    tail -n "${2:-120}" "$1" 2>/dev/null | hx_strip_ansi | tr -d '\000' | cut -c1-400
}

# ---------------------------------------------------------------- traffic (online speed)

HX_TRAFFIC_SAMPLE="$HX_RUN/traffic.sample"
HX_TRAFFIC_HISTORY="$HX_RUN/traffic.history"
HX_TRAFFIC_WINDOW_S=185
HX_TRAFFIC_KEEP_S=190
HX_TRAFFIC_HISTORY_MAX=110
HX_TRAFFIC_FRESH_S=6
HX_METRICS_URL="http://127.0.0.1:10086/debug/vars"

hx_xray_version_num() { # cached numeric Xray version (e.g. 26.12.22) or returns 1
    _xv=""
    if [ -s "$HX_DIR/xray-version" ]; then
        _xv=$(tr -d '\r\n ' < "$HX_DIR/xray-version" 2>/dev/null | sed 's/^v//')
    fi
    if [ -z "$_xv" ] && [ -f /opt/etc/xray/light-bundle ]; then
        _xv=$(awk '{ for (i=1; i<=NF; i++) if ($i ~ /^v[0-9]+\.[0-9]+\.[0-9]+/) { sub(/^v/, "", $i); print $i; exit } }' /opt/etc/xray/light-bundle 2>/dev/null)
    fi
    case "$_xv" in
        [0-9]*.[0-9]*.[0-9]*) printf '%s' "$_xv"; return 0 ;;
    esac
    return 1
}

hx_traffic_metrics_live() { # Xray >= 26.12.22 updates outbound downlink counters live
    _xl=$(hx_xray_version_num 2>/dev/null) || return 1
    awk -v v="$_xl" 'BEGIN {
        split(v, p, ".");
        if (p[1]+0 > 26) exit 0;
        if (p[1]+0 == 26 && p[2]+0 > 12) exit 0;
        if (p[1]+0 == 26 && p[2]+0 == 12 && p[3]+0 >= 22) exit 0;
        exit 1;
    }'
}

hx_traffic_iface() { # active uplink netdev for the Xray connection
    _if=$(hx_uplink_iface)
    if [ -z "$_if" ] || [ ! -d "/sys/class/net/$_if" ]; then
        _if=$(ip route show default 2>/dev/null | awk 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
    fi
    case "$_if" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ -d "/sys/class/net/$_if" ] || return 1
    printf '%s' "$_if"
}

hx_traffic_metrics() { # echoes "downlink uplink" of active Xray VLESS outbounds, or returns 1
    _tm=$(curl -sS --connect-timeout 1 --max-time 2 "$HX_METRICS_URL" 2>/dev/null) || return 1
    [ -n "$_tm" ] || return 1
    _tm_tags=$(jq -r '[.outbounds[]? | select((.protocol // "") == "vless") | (.tag // "") | select(. != "")] | join(",")' "$HX_OUTBOUNDS" 2>/dev/null)
    [ -n "$_tm_tags" ] || _tm_tags="proxy"
    _tm_vals=$(printf '%s' "$_tm" | jq -r --arg tags "$_tm_tags" '
        ($tags | split(",") | map(select(. != ""))) as $t |
        (.stats.outbound // {}) as $o |
        reduce $t[] as $tag ({d:0, u:0};
            .d += (($o[$tag].downlink // 0) | tonumber) |
            .u += (($o[$tag].uplink // 0) | tonumber)
        ) | "\(.d) \(.u)"
    ' 2>/dev/null) || return 1
    _tm_d=$(printf '%s' "$_tm_vals" | awk '{print $1}')
    _tm_u=$(printf '%s' "$_tm_vals" | awk '{print $2}')
    case "$_tm_d" in ''|*[!0-9]*) return 1 ;; esac
    case "$_tm_u" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s %s\n' "$_tm_d" "$_tm_u"
}

hx_traffic_read() { # echoes "source iface rx tx rxspeed txspeed label" or returns 1
    # 1) Xray StatsService metrics: exact tunnel bytes per active VLESS outbound
    #    (including all Auto balancer outbounds). Works in XKeen Redirect mode,
    #    where LAN TCP traffic enters Xray port 1181 directly and never passes
    #    through the NDMS Proxy0 interface.
    #    Xray < 26.12.22 buffers outbound downlink until a connection closes, so
    #    the live graph would stay at zero during downloads. Use metrics only on
    #    26.12.22+ where downlink counters are updated while the stream is open.
    if hx_traffic_metrics_live; then
        _m=$(hx_traffic_metrics) || _m=""
        if [ -n "$_m" ]; then
            set -- $_m
            printf 'metrics xray %s %s - - Xray / туннель\n' "$1" "$2"
            return 0
        fi
    fi
    # 2) Fallback: kernel counters of the WAN uplink. Xray outbounds are bound
    #    to this netdev (sockopt.interface), so tunnel traffic always shows up
    #    here in real time even on older Xray cores without live downlink stats.
    _if=$(hx_traffic_iface) || _if=""
    if [ -n "$_if" ]; then
        _rx=$(cat "/sys/class/net/$_if/statistics/rx_bytes" 2>/dev/null)
        _tx=$(cat "/sys/class/net/$_if/statistics/tx_bytes" 2>/dev/null)
        case "$_rx" in ''|*[!0-9]*) _rx="" ;; esac
        case "$_tx" in ''|*[!0-9]*) _tx="" ;; esac
        if [ -n "$_rx" ] && [ -n "$_tx" ]; then
            printf 'iface %s %s %s - - WAN / %s\n' "$_if" "$_rx" "$_tx" "$_if"
            return 0
        fi
    fi
    # 3) Last resort: native NDMS Proxy0 counters. They only count traffic
    #    explicitly routed through Proxy0 and can stay stale with XKeen
    #    Redirect-only routing.
    _p=$(hx_ndmc -c "show interface Proxy0 stat" 2>/dev/null) || _p=""
    if [ -n "$_p" ]; then
        _rx=$(printf '%s\n' "$_p" | awk '/rxbytes:/ { print $2; exit }')
        _tx=$(printf '%s\n' "$_p" | awk '/txbytes:/ { print $2; exit }')
        _rs=$(printf '%s\n' "$_p" | awk '/rxspeed:/ { print $2; exit }')
        _ts=$(printf '%s\n' "$_p" | awk '/txspeed:/ { print $2; exit }')
        case "$_rx" in ''|*[!0-9]*) _rx="" ;; esac
        case "$_tx" in ''|*[!0-9]*) _tx="" ;; esac
        case "$_rs" in ''|*[!0-9]*) _rs="-" ;; esac
        case "$_ts" in ''|*[!0-9]*) _ts="-" ;; esac
        if [ -n "$_rx" ] && [ -n "$_tx" ]; then
            printf 'proxy0 Proxy0 %s %s %s %s Xray / Proxy0\n' "$_rx" "$_tx" "$_rs" "$_ts"
            return 0
        fi
    fi
    return 1
}

# Convert the last stored counters sample into smoothed rates (bytes/s).
# $1=mono $2=source $3=iface $4=rx $5=tx $6=rxspeed $7=txspeed
# echoes "rx_bps tx_bps dt"
hx_traffic_rates() {
    _tr_mono=$1; _tr_src=$2; _tr_if=$3; _tr_rx=$4; _tr_tx=$5; _tr_rs=$6; _tr_ts=$7
    _tr_pts=0; _tr_psrc=""; _tr_pif=""; _tr_prx=0; _tr_ptx=0
    if [ -f "$HX_TRAFFIC_SAMPLE" ]; then
        read -r _tr_pts _tr_psrc _tr_pif _tr_prx _tr_ptx < "$HX_TRAFFIC_SAMPLE" 2>/dev/null || {
            _tr_pts=0; _tr_psrc=""; _tr_pif=""; _tr_prx=0; _tr_ptx=0
        }
    fi
    case "$_tr_pts" in ''|*[!0-9.]*) _tr_pts=0 ;; esac
    case "$_tr_prx" in ''|*[!0-9]*) _tr_prx=0 ;; esac
    case "$_tr_ptx" in ''|*[!0-9]*) _tr_ptx=0 ;; esac
    if [ "$_tr_psrc" = "$_tr_src" ] && [ "$_tr_pif" = "$_tr_if" ]; then
        _tr_calc=$(awk -v t="$_tr_mono" -v pt="$_tr_pts" -v rx="$_tr_rx" -v prx="$_tr_prx" -v tx="$_tr_tx" -v ptx="$_tr_ptx" 'BEGIN {
            dt = t - pt
            if (dt < 0.05) dt = 0
            rxb = 0; txb = 0
            if (dt > 0 && rx >= prx && tx >= ptx) {
                rxb = (rx - prx) / dt
                txb = (tx - ptx) / dt
            }
            printf "%.0f %.0f %.3f", rxb, txb, dt
        }')
    else
        _tr_calc="0 0 0.000"
    fi
    set -- $_tr_calc
    _tr_rxb=$1; _tr_txb=$2; _tr_dt=$3
    case "$_tr_rs" in ''|*[!0-9]*) _tr_rs="" ;; esac
    case "$_tr_ts" in ''|*[!0-9]*) _tr_ts="" ;; esac
    if [ "$_tr_src" = "proxy0" ] && [ -n "$_tr_rs" ] && [ -n "$_tr_ts" ]; then
        # Use NDMS native smoothed speed only when it reports non-zero values;
        # otherwise keep the counter delta computed above.
        if [ "$_tr_rs" != "0" ] || [ "$_tr_ts" != "0" ]; then
            set -- $(awk -v r="$_tr_rs" -v t="$_tr_ts" 'BEGIN { printf "%.0f %.0f", r / 8, t / 8 }')
            _tr_rxb=$1; _tr_txb=$2
        fi
    fi
    printf '%s %s %s' "$_tr_rxb" "$_tr_txb" "$_tr_dt"
}

hx_traffic_sample_save() { # $1=mono $2=source $3=iface $4=rx $5=tx
    ( umask 077
      printf '%s %s %s %s %s\n' "$1" "$2" "$3" "$4" "$5" > "$HX_TRAFFIC_SAMPLE.$$" 2>/dev/null \
          && mv -f "$HX_TRAFFIC_SAMPLE.$$" "$HX_TRAFFIC_SAMPLE" 2>/dev/null
    ) || true
}

hx_traffic_history_append() { # $1=mono $2=rx_bps $3=tx_bps
    _hh_f="$HX_TRAFFIC_HISTORY"
    mkdir -p "$HX_RUN" 2>/dev/null
    ( umask 077; printf '%s %s %s\n' "$1" "$2" "$3" >> "$_hh_f" ) 2>/dev/null || return 0
    _hh_n=$(wc -l < "$_hh_f" 2>/dev/null | tr -d ' ')
    case "$_hh_n" in ''|*[!0-9]*) _hh_n=0 ;; esac
    if [ "$_hh_n" -gt "$HX_TRAFFIC_HISTORY_MAX" ]; then
        awk -v now="$1" -v keep="$HX_TRAFFIC_KEEP_S" '
            NF >= 3 && ($1 + 0) >= now - keep { lines[++n] = $0 }
            END {
                start = n - 104
                if (start < 1) start = 1
                for (i = start; i <= n; i++) print lines[i]
            }
        ' "$_hh_f" > "$_hh_f.$$" 2>/dev/null \
            && mv -f "$_hh_f.$$" "$_hh_f" 2>/dev/null
        rm -f "$_hh_f.$$" 2>/dev/null || true
    fi
    return 0
}

hx_traffic_history_json() { # $1=mono_now -> JSON array oldest..newest: {age,rx_bps,tx_bps}
    [ -r "$HX_TRAFFIC_HISTORY" ] || { printf '[]'; return 0; }
    jq -c -R -n --argjson now "$1" --argjson win "$HX_TRAFFIC_WINDOW_S" '
        [inputs | split(" ") | select(length >= 3) |
         ((.[0] | tonumber?) // null) as $m |
         ((.[1] | tonumber?) // null) as $r |
         ((.[2] | tonumber?) // null) as $x |
         select($m != null and $r != null and $x != null) |
         {age: ((($now - $m) * 100 | round) / 100), rx_bps: $r, tx_bps: $x} |
         select(.age >= 0 and .age <= $win)]
    ' "$HX_TRAFFIC_HISTORY" 2>/dev/null || printf '[]'
}

hx_traffic_sampler_tick() { # one background sample: counters sample + history point
    _st_mono=$(awk '{ print $1 }' /proc/uptime 2>/dev/null)
    case "$_st_mono" in ''|*[!0-9.]*) return 1 ;; esac
    _st_read=$(hx_traffic_read 2>/dev/null) || return 1
    set -- $_st_read
    _st_src=$1; _st_if=$2; _st_rx=$3; _st_tx=$4; _st_rs=$5; _st_ts=$6
    case "$_st_rx" in ''|*[!0-9]*) return 1 ;; esac
    case "$_st_tx" in ''|*[!0-9]*) return 1 ;; esac
    _st_rates=$(hx_traffic_rates "$_st_mono" "$_st_src" "$_st_if" "$_st_rx" "$_st_tx" "$_st_rs" "$_st_ts")
    set -- $_st_rates
    _st_rxb=$1; _st_txb=$2
    case "$_st_rxb" in ''|*[!0-9]*) _st_rxb=0 ;; esac
    case "$_st_txb" in ''|*[!0-9]*) _st_txb=0 ;; esac
    hx_traffic_sample_save "$_st_mono" "$_st_src" "$_st_if" "$_st_rx" "$_st_tx"
    hx_traffic_history_append "$_st_mono" "$_st_rxb" "$_st_txb"
    return 0
}

hx_traffic_json() { # online counters, rates (bytes/s) and 3-minute history
    _unix=$(now_ts)
    _mono=$(awk '{ print $1 }' /proc/uptime 2>/dev/null)
    _running=0
    hx_xray_running && _running=1
    _sample=$(hx_traffic_read 2>/dev/null) || {
        _hist=$(hx_traffic_history_json "$_mono")
        case "$_hist" in \[*\]) ;; *) _hist='[]' ;; esac
        jq -cn --argjson run "$_running" --argjson ts "$_unix" --argjson hist "$_hist" \
            '{ok:true, available:false, error:"Нет доступа к счётчикам интерфейса", xray_running:$run, ts:$ts, history:$hist}'
        return 0
    }
    set -- $_sample
    _src=$1; _iface=$2; _rx=$3; _tx=$4; _rs=$5; _ts=$6
    shift 6
    _label="$*"

    # The background sampler (traffic-sampler.sh) owns the counters sample and
    # keeps history fresh. Reuse its latest rate when it is fresh so page polls
    # do not shorten the sampling interval; otherwise compute on demand and
    # append the point so the graph keeps moving even without the sampler.
    _fresh=0; _rxb=0; _txb=0; _dt=0
    if [ -r "$HX_TRAFFIC_HISTORY" ]; then
        set -- $(tail -n 1 "$HX_TRAFFIC_HISTORY" 2>/dev/null)
        if [ "$#" -ge 3 ]; then
            _lm=$1; _lrx=$2; _ltx=$3
            case "$_lm" in ''|*[!0-9.]*) _lm="" ;; esac
            case "$_lrx" in ''|*[!0-9]*) _lrx="" ;; esac
            case "$_ltx" in ''|*[!0-9]*) _ltx="" ;; esac
            if [ -n "$_lm" ] && [ -n "$_lrx" ] && [ -n "$_ltx" ]; then
                _lage=$(awk -v now="$_mono" -v m="$_lm" 'BEGIN { printf "%.3f", now - m }')
                if awk -v a="$_lage" -v lim="$HX_TRAFFIC_FRESH_S" 'BEGIN { exit !(a >= 0 && a <= lim) }'; then
                    _rxb=$_lrx; _txb=$_ltx; _dt=$_lage; _fresh=1
                fi
            fi
        fi
    fi
    if [ "$_fresh" != "1" ]; then
        set -- $(hx_traffic_rates "$_mono" "$_src" "$_iface" "$_rx" "$_tx" "$_rs" "$_ts")
        _rxb=$1; _txb=$2; _dt=$3
        hx_traffic_sample_save "$_mono" "$_src" "$_iface" "$_rx" "$_tx"
        hx_traffic_history_append "$_mono" "$_rxb" "$_txb"
    fi
    case "$_rxb" in ''|*[!0-9]*) _rxb=0 ;; esac
    case "$_txb" in ''|*[!0-9]*) _txb=0 ;; esac
    case "$_dt" in ''|*[!0-9.]*) _dt=0 ;; esac
    _hist=$(hx_traffic_history_json "$_mono")
    case "$_hist" in \[*\]) ;; *) _hist='[]' ;; esac

    jq -cn --arg src "$_src" --arg iface "$_iface" --arg label "$_label" \
        --argjson rx "$_rx" --argjson tx "$_tx" \
        --argjson rxb "$_rxb" --argjson txb "$_txb" --argjson dt "$_dt" \
        --argjson ts "$_unix" --argjson run "$_running" --argjson hist "$_hist" \
        '{ok:true, available:true, source:$src, iface:$iface, label:$label,
          rx_bytes:$rx, tx_bytes:$tx, rx_bps:$rxb, tx_bps:$txb,
          interval_s:$dt, ts:$ts, xray_running:$run, history:$hist}'
}
