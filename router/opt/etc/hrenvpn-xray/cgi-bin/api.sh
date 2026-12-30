#!/bin/sh
# hrenvpn-xray: JSON API (CGI). All state-changing routes are POST + X-HX: 1.

HX_SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
. "$HX_SELF_DIR/../lib.sh" || { printf 'Status: 500\r\nContent-Type: application/json\r\n\r\n{"ok":false,"error":"lib missing"}'; exit 0; }
. "$HX_SELF_DIR/../ops.sh" || { printf 'Status: 500\r\nContent-Type: application/json\r\n\r\n{"ok":false,"error":"ops missing"}'; exit 0; }

HX_EXTRA_HEADERS=""

hx_respond() { # $1 status $2 json
    printf 'Status: %s\r\n' "$1"
    printf 'Content-Type: application/json; charset=utf-8\r\n'
    printf 'Cache-Control: no-store\r\n'
    [ -n "$HX_EXTRA_HEADERS" ] && printf '%b' "$HX_EXTRA_HEADERS"
    printf '\r\n%s\n' "$2"
}

hx_ok() { hx_respond "200 OK" "$1"; }

hx_fail() { # $1 code $2 message $3 extra object (optional)
    if [ -n "${3:-}" ]; then
        body=$(jq -cn --arg e "$2" --argjson x "$3" '{ok:false, error:$e} + $x')
    else
        body=$(jq -cn --arg e "$2" '{ok:false, error:$e}')
    fi
    hx_respond "$1" "$body"
}

hx_body() {
    len="${CONTENT_LENGTH:-0}"
    case "$len" in ''|*[!0-9]*) len=0 ;; esac
    [ "$len" -gt 65536 ] && { HX_BODY_ERR="too_large"; return 1; }
    [ "$len" -gt 0 ] || { HX_BODY=""; return 0; }
    HX_BODY=$(dd bs="$len" count=1 2>/dev/null)
    if ! printf '%s' "$HX_BODY" | jq -e 'type == "object"' >/dev/null 2>&1; then
        HX_BODY_ERR="bad_json"; return 1
    fi
    return 0
}

hx_route() {
    r="${PATH_INFO:-}"
    [ -n "$r" ] || r="${REQUEST_URI:-}"
    r="${r%%\?*}"
    r=$(printf '%s' "$r" | sed 's#^/cgi-bin/api\.sh##; s#^/api##')
    r="${r#/}"
    r="${r%/}"
    printf '%s' "$r"
}

ROUTE=$(hx_route)
METHOD="${REQUEST_METHOD:-GET}"
ORIGIN="${HTTP_ORIGIN:-}"
HOST="${HTTP_HOST:-192.168.1.1:8095}"

# Same-origin check for browser requests.
if [ -n "$ORIGIN" ]; then
    case "$ORIGIN" in
        "http://$HOST"|"https://$HOST") ;;
        *) hx_fail "403 Forbidden" "Запрос с другого источника отклонён"; exit 0 ;;
    esac
fi

if [ "$METHOD" = "POST" ]; then
    if [ "${HTTP_X_HX:-}" != "1" ]; then
        hx_fail "403 Forbidden" "Недостаточно заголовков запроса"; exit 0
    fi
fi

# ---------------------------------------------------------------- public routes
case "$ROUTE" in
    session)
        if hx_session_valid; then
            hx_ok "$(jq -cn --arg u "$HX_SESSION_USER" '{authed:true, user:$u}')"
        else
            hx_ok '{"authed":false}'
        fi
        exit 0
        ;;
    login)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        if ! hx_login_lock; then
            HX_EXTRA_HEADERS="Retry-After: 5\r\n"
            hx_fail "429 Too Many Requests" "Слишком много попыток входа. Повторите позже"; exit 0
        fi
        if hx_login_blocked; then
            hx_login_unlock
            HX_EXTRA_HEADERS="Retry-After: 600\r\n"
            hx_fail "429 Too Many Requests" "Слишком много попыток входа. Повторите через 10 минут"; exit 0
        fi
        if ! hx_body; then
            hx_login_unlock
            hx_fail "400 Bad Request" "Некорректный запрос"; exit 0
        fi
        login=$(printf '%s' "$HX_BODY" | jq -r '.login // ""')
        pass=$(printf '%s' "$HX_BODY" | jq -r '.password // ""')
        if [ -z "$login" ] || [ -z "$pass" ]; then
            hx_login_unlock
            hx_fail "400 Bad Request" "Укажите логин и пароль"; exit 0
        fi
        if [ "${#login}" -gt 128 ] || [ "${#pass}" -gt 256 ]; then
            hx_login_unlock
            hx_fail "400 Bad Request" "Слишком длинный логин или пароль"; exit 0
        fi
        hx_ndm_auth_verify "$login" "$pass"; rc=$?
        if [ "$rc" = "2" ]; then
            hx_login_unlock
            hx_log "login unavailable: NDMS auth error ip=$(hx_client_ip)"
            hx_fail "502 Bad Gateway" "Сервис авторизации роутера недоступен"; exit 0
        fi
        if [ "$rc" != "0" ]; then
            hx_login_fail
            hx_login_unlock
            hx_log "login failed ip=$(hx_client_ip)"
            hx_fail "401 Unauthorized" "Неверный логин или пароль"; exit 0
        fi
        hx_login_reset
        hx_login_unlock
        hx_session_create "$login"
        HX_EXTRA_HEADERS="Set-Cookie: hx_session=$SESSION_TOKEN; Path=/; HttpOnly; SameSite=Strict; Max-Age=604800\r\n"
        hx_log "login ok user=$login ip=$(hx_client_ip)"
        hx_ok "$(jq -cn --arg u "$login" '{ok:true, user:$u}')"
        exit 0
        ;;
    logout)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_session_destroy
        HX_EXTRA_HEADERS="Set-Cookie: hx_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0\r\n"
        hx_ok '{"ok":true}'
        exit 0
        ;;
esac

# ---------------------------------------------------------------- everything below requires auth
if ! hx_session_valid; then
    hx_fail "401 Unauthorized" "Требуется вход"
    exit 0
fi

hx_state_init

case "$ROUTE" in
    status)
        running=0; pid=""; port=0
        if hx_xray_running; then running=1; pid=$(hx_xray_pid | awk '{print $1}'); fi
        hx_port_listening 1181 && port=1
        active=$(jq -c '.active_server // ""' "$HX_STATE")
        active_sub=$(jq -c '.active_sub // ""' "$HX_STATE")
        srv=$(jq -c --argjson id "$active" '[.subscriptions[].servers[] | select(.id == $id)][0] // null' "$HX_STATE" \
            | jq -c 'if . == null then null else {id,name,host,port,type,security,sni,ping,ping_ts,kind:(.kind // "vless"),targets:(.targets // [])} end')
        subs=$(jq '[.subscriptions[] | {id,name,count:(.servers|length),last_fetch,last_status,last_error,skipped}]' "$HX_STATE")
        stale=$(hx_active_stale)
        uplink=$(hx_uplink_iface)
        uplink_ifaces=$(hx_uplink_interfaces_json)
        case "$uplink_ifaces" in \[*\]) ;; *) uplink_ifaces='[]' ;; esac
        avail=$(awk '/MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null); [ -n "$avail" ] || avail=0
        total=$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null); [ -n "$total" ] || total=0
        disk=$(df -Pk /opt 2>/dev/null | awk 'NR==2 {print $4}'); [ -n "$disk" ] || disk=0
        up=$(awk '{print int($1)}' /proc/uptime 2>/dev/null); [ -n "$up" ] || up=0
        load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)
        hx_ok "$(jq -cn \
            --argjson running "$running" --arg pid "$pid" --argjson port "$port" \
            --argjson active "$srv" --argjson active_sub "$active_sub" \
            --argjson subs "$subs" --argjson avail "$avail" --argjson total "$total" \
            --argjson disk "$disk" --argjson uptime "$up" --arg load "$load" --argjson now "$(now_ts)" \
            --arg user "$HX_SESSION_USER" --argjson stale "$stale" --arg uplink "$uplink" \
            --argjson uplink_ifaces "$uplink_ifaces" \
            --arg version "$(hx_app_version)" \
            '{ok:true, version:$version, xray:{running:$running, pid:$pid, port_1181:$port}, active_server:$active, active_sub:$active_sub,
              active_stale:$stale,
              uplink_iface:$uplink,
              uplink_interfaces:$uplink_ifaces,
              subscriptions:$subs, system:{mem_available_kb:$avail, mem_total_kb:$total, opt_free_kb:$disk, uptime_s:$uptime, load:$load},
              user:$user, now:$now}')"
        exit 0
        ;;
    traffic)
        hx_ok "$(hx_traffic_json)"
        exit 0
        ;;
    update)
        hx_ok "$(hx_app_update_json)"
        exit 0
        ;;
    update/check)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        if hx_app_update_running_kind >/dev/null 2>&1; then
            hx_fail "409 Conflict" "Обновление уже выполняется"; exit 0
        fi
        hx_app_update_check; _urc=$?
        _au=$(hx_app_update_json)
        if [ "$_urc" = "0" ]; then
            hx_log "app update check local=$(hx_app_version) remote=$(printf '%s' "$_au" | jq -r '.remote_version // ""' 2>/dev/null) available=$(printf '%s' "$_au" | jq -r '.available // false' 2>/dev/null)"
            hx_ok "$(jq -cn --argjson upd "$_au" '{ok:true, app_update:$upd}')"
        elif [ "$_urc" = "2" ]; then
            hx_fail "500 Internal Server Error" "${APP_UPDATE_ERR:-Не удалось сохранить состояние}" "$(jq -cn --argjson upd "$_au" '{app_update:$upd}')"
        else
            hx_fail "502 Bad Gateway" "${APP_UPDATE_ERR:-Не удалось проверить обновления}" "$(jq -cn --argjson upd "$_au" '{app_update:$upd}')"
        fi
        exit 0
        ;;
    update/run)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        if ! hx_app_update_lock_acquire manual; then
            hx_fail "409 Conflict" "Обновление уже выполняется"; exit 0
        fi
        ( /opt/bin/env -i PATH="/opt/bin:/opt/sbin:/usr/bin:/bin:/usr/sbin:/sbin" HOME=/root HX_UPDATE_LOCK_HELD=1 /opt/etc/hrenvpn-xray/update.sh install >/dev/null 2>&1 & )
        hx_log "app update requested by $HX_SESSION_USER"
        _au=$(hx_app_update_json)
        hx_ok "$(jq -cn --argjson upd "$_au" '{ok:true, started:true, app_update:$upd}')"
        exit 0
        ;;
    update/auto)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        has_en=$(printf '%s' "$HX_BODY" | jq -r 'has("enabled")' 2>/dev/null)
        has_iv=$(printf '%s' "$HX_BODY" | jq -r 'has("interval")' 2>/dev/null)
        [ "$has_en" = "true" ] || [ "$has_iv" = "true" ] || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        en=""; iv=""
        if [ "$has_en" = "true" ]; then
            en=$(printf '%s' "$HX_BODY" | jq -r 'if (.enabled | type) == "boolean" then (.enabled | tostring) else "bad" end' 2>/dev/null)
            case "$en" in true|false) ;; *) hx_fail "400 Bad Request" "Некорректное значение"; exit 0 ;; esac
        fi
        if [ "$has_iv" = "true" ]; then
            iv=$(printf '%s' "$HX_BODY" | jq -r 'if (.interval | type) == "number" and (.interval == (.interval | floor)) then (.interval | tostring) else "bad" end' 2>/dev/null)
            case "$iv" in 3600|10800|21600|43200|86400) ;; *) hx_fail "400 Bad Request" "Недопустимый интервал"; exit 0 ;; esac
        fi
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        ts=$(now_ts); tmp="$HX_RUN/appauto.$$.json"; save_ok=0
        if jq --argjson ts "$ts" --arg en "$en" --arg iv "$iv" '
            (.app_update // {}) as $a |
            (if $en != "" then ($en == "true") else ($a.enabled // false) end) as $newen |
            (if $iv != "" then ($iv | tonumber) else ($a.interval // 21600) end) as $newiv |
            .app_update = ($a + {enabled:$newen, interval:$newiv}) | .updated = $ts' "$HX_STATE" > "$tmp" 2>/dev/null \
            && cat "$tmp" | hx_state_save; then
            save_ok=1
        fi
        rm -f "$tmp"
        if [ "$save_ok" != "1" ]; then
            hx_unlock
            hx_fail "500 Internal Server Error" "Не удалось сохранить состояние"
            exit 0
        fi
        newen=$(jq -r '.app_update.enabled // false' "$HX_STATE" 2>/dev/null)
        newiv=$(jq -r '.app_update.interval // 21600' "$HX_STATE" 2>/dev/null)
        hx_unlock
        hx_log "app update settings enabled=$newen interval=$newiv"
        if [ "$newen" = "true" ]; then
            ( /opt/bin/env -i PATH="/opt/bin:/opt/sbin:/usr/bin:/bin:/usr/sbin:/sbin" HOME=/root /opt/etc/hrenvpn-xray/update.sh auto >/dev/null 2>&1 & )
        fi
        _au=$(hx_app_update_json)
        hx_ok "$(jq -cn --argjson upd "$_au" '{ok:true, app_update:$upd}')"
        exit 0
        ;;
    xray-update)
        hx_ok "$(hx_xray_update_json)"
        exit 0
        ;;
    xray-update/check)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        if hx_xray_update_running_kind >/dev/null 2>&1; then
            hx_fail "409 Conflict" "Обновление Xray уже выполняется"; exit 0
        fi
        hx_xray_update_check; _xrc=$?
        _xu=$(hx_xray_update_json)
        if [ "$_xrc" = "0" ]; then
            hx_log "xray update check local=$(printf '%s' "$_xu" | jq -r '.local_version // ""' 2>/dev/null) target=$(printf '%s' "$_xu" | jq -r '.target_version // ""' 2>/dev/null) latest=$(printf '%s' "$_xu" | jq -r '.latest_version // ""' 2>/dev/null) source=$(printf '%s' "$_xu" | jq -r '.source // ""' 2>/dev/null) available=$(printf '%s' "$_xu" | jq -r '.available // false' 2>/dev/null)"
            hx_ok "$(jq -cn --argjson upd "$_xu" '{ok:true, xray_update:$upd}')"
        elif [ "$_xrc" = "2" ]; then
            hx_fail "500 Internal Server Error" "${XRAY_UPDATE_ERR:-Не удалось сохранить состояние}" "$(jq -cn --argjson upd "$_xu" '{xray_update:$upd}')"
        else
            hx_fail "502 Bad Gateway" "${XRAY_UPDATE_ERR:-Не удалось проверить обновление Xray}" "$(jq -cn --argjson upd "$_xu" '{xray_update:$upd}')"
        fi
        exit 0
        ;;
    xray-update/run)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        if ! hx_xray_update_lock_acquire manual; then
            hx_fail "409 Conflict" "Обновление Xray уже выполняется"; exit 0
        fi
        ( /opt/bin/env -i PATH="/opt/bin:/opt/sbin:/usr/bin:/bin:/usr/sbin:/sbin" HOME=/root HX_XRAY_UPDATE_LOCK_HELD=1 /opt/etc/hrenvpn-xray/update-xray.sh install >/dev/null 2>&1 & )
        hx_log "xray update requested by $HX_SESSION_USER"
        _xu=$(hx_xray_update_json)
        hx_ok "$(jq -cn --argjson upd "$_xu" '{ok:true, started:true, xray_update:$upd}')"
        exit 0
        ;;
    servers)
        stale=$(hx_active_stale)
        aprog='null'
        if [ -f "$HX_RUN/auto-select.progress" ]; then
            _p=$(cat "$HX_RUN/auto-select.progress" 2>/dev/null)
            if printf '%s' "$_p" | jq -e 'type == "object"' >/dev/null 2>&1; then aprog="$_p"; fi
        fi
        health='null'
        if [ -f "$HX_HEALTH_FILE" ]; then
            _h=$(cat "$HX_HEALTH_FILE" 2>/dev/null)
            if printf '%s' "$_h" | jq -e 'type == "object"' >/dev/null 2>&1; then health="$_h"; fi
        fi
        hx_ok "$(jq -c --argjson stale "$stale" --argjson prog "$aprog" --argjson health "$health" --argjson sub_auto "$(hx_sub_auto_json)" --argjson auto_apply "$(hx_auto_apply_json)" --argjson now "$(now_ts)" '
            ((.auto_select // {})) as $a |
            (if ($prog != null and (($prog.started // 0) + 1800 > $now)) then $prog else null end) as $pr |
            {
              ok:true,
              active_server:(.active_server // ""),
              active_sub:(.active_sub // ""),
              active_stale:$stale,
              updated:(.updated // 0),
              sub_auto:$sub_auto,
              auto_apply:$auto_apply,
              auto_select: {
                enabled:($a.enabled // false),
                exclude:($a.exclude // []),
                results:($a.results // {}),
                last_run:($a.last_run // 0),
                last_trigger:($a.last_trigger // ""),
                last_winner:($a.last_winner // ""),
                last_winner_name:($a.last_winner_name // ""),
                last_applied:($a.last_applied // 0),
                last_decision:($a.last_decision // ""),
                last_error:($a.last_error // ""),
                run_requested:($a.run_requested // 0),
                running:($pr != null),
                progress:$pr,
                health:(if $health == null then null else ($health | {
                  enabled:(.enabled // false),
                  ok:(if .ok == true then true elif .ok == false then false else null end),
                  ts:(.ts // 0),
                  latency_ms:(.latency_ms // 0),
                  error:(.error // ""),
                  local:(.local // false),
                  fail_count:(.fail_count // 0),
                  failover_ts:(.failover_ts // 0),
                  active:(.active // ""),
                  stale:(($now - (.ts // 0)) > 90)
                }) end)
              },
              subscriptions: [.subscriptions[] | {
                id, name, last_fetch:(.last_fetch // 0), last_status:(.last_status // ""),
                last_error:(.last_error // ""), skipped:(.skipped // 0), total:(.total // (.servers|length)),
                servers: [.servers[] | {id,name,host,port,type,security,sni,ping,ping_ts,kind:(.kind // "vless"),targets:(.targets // [])}]
              }]
            }' "$HX_STATE")"
        exit 0
        ;;
    ping)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        subid=$(printf '%s' "$HX_BODY" | jq -r '.id // ""')
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        if [ -n "$subid" ]; then
            targets=$(jq -r --arg s "$subid" '.subscriptions[] | select(.id == $s) | .servers[] | select((.kind // "") != "auto" and (.type // "") != "auto") | [.id,.host,(.port|tostring)] | @tsv' "$HX_STATE")
        else
            targets=$(jq -r '.subscriptions[] | .servers[] | select((.kind // "") != "auto" and (.type // "") != "auto") | [.id,.host,(.port|tostring)] | @tsv' "$HX_STATE")
        fi
        results="{}"
        ts=$(now_ts)
        rm -f "$HX_RUN/ping.$$.tsv"
        printf '%s\n' "$targets" | while IFS='	' read -r sid shost sport; do
            [ -n "$sid" ] || continue
            ms=$(hx_ping_host "$shost" "$sport")
            printf '%s\t%s\t%s\n' "$sid" "$ms" "$ts" >> "$HX_RUN/ping.$$.tsv"
        done
        if [ -f "$HX_RUN/ping.$$.tsv" ]; then
            results=$(jq -Rn '[inputs | split("\t") | {(.[0]): (if (.[1] // "") == "" then null else (.[1]|tonumber) end)}] | add // {}' < "$HX_RUN/ping.$$.tsv")
            tmp="$HX_RUN/statework.$$"
            cp "$HX_STATE" "$tmp"
            while IFS='	' read -r sid ms ts; do
                [ -n "$sid" ] || continue
                if [ -n "$ms" ]; then
                    jq -c --arg id "$sid" --argjson ms "$ms" --argjson ts "$ts" \
                        '(.subscriptions[].servers[] | select(.id == $id)) |= (.ping = $ms | .ping_ts = $ts)' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
                else
                    jq -c --arg id "$sid" --argjson ts "$ts" \
                        '(.subscriptions[].servers[] | select(.id == $id)) |= (.ping = null | .ping_ts = $ts)' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
                fi
            done < "$HX_RUN/ping.$$.tsv"
            cat "$tmp" | hx_state_save
            rm -f "$HX_RUN/ping.$$.tsv" "$tmp" "$tmp.2"
        fi
        hx_unlock
        hx_ok "$(jq -cn --argjson p "$results" --argjson ts "$(now_ts)" '{ok:true, pings:$p, ts:$ts}')"
        exit 0
        ;;
    uplink)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "POST required"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Bad request"; exit 0; }
        iface=$(printf '%s' "$HX_BODY" | jq -r '.iface // ""' | tr -d '\r\n' | cut -c1-32)
        case "$iface" in
            ""|auto) iface="" ;;
            *)
                case "$iface" in
                    lo|*[!A-Za-z0-9._-]* ) hx_fail "400 Bad Request" "Bad interface name"; exit 0 ;;
                esac
                [ -d "/sys/class/net/$iface" ] || { hx_fail "400 Bad Request" "Интерфейс не найден на роутере: $iface"; exit 0; }
                ;;
        esac
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Busy"; exit 0; fi
        tmp="$HX_RUN/statework.$"
        manual=false
        [ -n "$iface" ] && manual=true
        jq --arg iface "$iface" --argjson manual "$manual" \
            '.uplink_iface = $iface | .uplink_manual = $manual | .updated = (now|floor)' "$HX_STATE" > "$tmp" 2>/dev/null \
            && cat "$tmp" | hx_state_save
        rm -f "$tmp"
        hx_unlock
        hx_log "uplink iface set to '${iface:-auto}' by $HX_SESSION_USER (manual=$manual)"
        hx_ok "$(jq -cn --arg iface "$iface" '{ok:true, uplink_iface:$iface}')"
        exit 0
        ;;
    subscriptions/add)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        name=$(printf '%s' "$HX_BODY" | jq -r '.name // ""'); url=$(printf '%s' "$HX_BODY" | jq -r '.url // ""')
        url=$(printf '%s' "$url" | tr -d '[:space:]'); name=$(printf '%s' "$name" | cut -c1-60)
        case "$url" in
            http://?*|https://?*) ;;
            *) hx_fail "400 Bad Request" "Ссылка подписки должна начинаться с http:// или https://"; exit 0 ;;
        esac
        [ "${#url}" -le 600 ] || { hx_fail "400 Bad Request" "Слишком длинная ссылка"; exit 0; }
        hx_state_init
        if jq -e --arg u "$url" 'any(.subscriptions[]?; .url == $u)' "$HX_STATE" >/dev/null 2>&1; then
            hx_fail "409 Conflict" "Эта подписка уже добавлена"; exit 0
        fi
        hx_log "subscription add: fetching"
        if ! hx_fetch_sub "$url"; then
            err="$SUB_ERR"; hx_fetch_cleanup
            hx_fail "502 Bad Gateway" "$err"
            exit 0
        fi
        pf="$HX_RUN/parsed.$$.jsonl"
        hx_parse_links "$SUB_FILE" > "$pf"
        servers=$(hx_build_servers "$pf")
        summary=$(hx_summary_json "$SUB_FILE" "$servers")
        regcnt=$(printf '%s' "$servers" | jq 'length')
        autos='[]'
        if hx_fetch_auto_config "$url"; then
            autos=$(hx_build_auto_servers "$SUB_AUTO_FILE" 2>/dev/null) || autos='[]'
            [ -n "$autos" ] || autos='[]'
            if ! printf '%s' "$autos" | jq -e 'type == "array"' >/dev/null 2>&1; then autos='[]'; fi
        fi
        autocnt=$(printf '%s' "$autos" | jq 'length' 2>/dev/null || echo 0)
        allservers=$(jq -cn --argjson reg "$servers" --argjson auto "$autos" '$reg + $auto' 2>/dev/null) || allservers="$servers"
        totalcnt=$((regcnt + autocnt))
        rm -f "$pf"
        hx_fetch_cleanup
        if [ "$totalcnt" -eq 0 ]; then
            hx_fail "422 Unprocessable Entity" "В подписке нет поддерживаемых серверов или авто-профилей" "$summary"
            exit 0
        fi
        if [ -z "$name" ]; then
            name=$(printf '%s' "$url" | sed -E 's#^https?://([^/:]+).*#\1#')
        fi
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        ts=$(now_ts)
        newstate=$(jq -c --arg name "$name" --arg url "$url" --argjson servers "$allservers" --argjson ts "$ts" --argjson sum "$summary" '
            .next_id = ((.next_id // 1)) |
            .subscriptions += [{
                id: ("sub" + (.next_id | tostring)),
                name: $name, url: $url, added: $ts, last_fetch: $ts,
                last_status: "ok", last_error: "",
                total: $sum.total, skipped: $sum.skipped,
                servers: $servers
            }] |
            .next_id = (.next_id + 1) | .updated = $ts' "$HX_STATE")
        if ! printf '%s' "$newstate" | hx_state_save; then
            hx_unlock; hx_fail "500 Internal Server Error" "Не удалось сохранить состояние"; exit 0
        fi
        subid=$(printf '%s' "$newstate" | jq -r '.subscriptions[-1].id')
        hx_unlock
        hx_log "subscription added id=$subid servers=$totalcnt regular=$regcnt auto=$autocnt skipped=$(printf '%s' "$summary" | jq -r '.skipped')"
        hx_ok "$(jq -cn --arg id "$subid" --arg name "$name" --argjson servers "$allservers" --argjson sum "$summary" --argjson ac "$autocnt" \
            '{ok:true, id:$id, name:$name, summary:$sum, auto_count:$ac, servers:[$servers[] | {id,name,host,port,type,security,sni,kind:(.kind // "vless"),targets:(.targets // [])}]}')"
        exit 0
        ;;
    subscriptions/refresh)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        want=$(printf '%s' "$HX_BODY" | jq -r '.id // ""')
        if [ -n "$want" ]; then
            jq -e --arg id "$want" 'any(.subscriptions[]?; .id == $id)' "$HX_STATE" >/dev/null 2>&1 \
                || { hx_fail "404 Not Found" "Подписка не найдена"; exit 0; }
        else
            jq -e '(.subscriptions // []) | length > 0' "$HX_STATE" >/dev/null 2>&1 \
                || { hx_fail "404 Not Found" "Подписка не найдена"; exit 0; }
        fi
        if ! hx_refresh_lock_acquire; then
            hx_fail "409 Conflict" "Обновление подписок уже выполняется"; exit 0
        fi
        printf '%s\n' manual > "$HX_RUN/sub-refresh.lock/kind" 2>/dev/null
        hx_subs_refresh "$want"; rc=$?
        hx_refresh_lock_release
        if [ "$rc" = "0" ] && [ -z "$want" ] && [ -n "$REFRESH_JSON" ]; then
            _mnow=$(now_ts)
            _msum=$(hx_sub_auto_sum "$REFRESH_JSON" "$_mnow")
            if [ -n "$_msum" ]; then
                _mst=$(printf '%s' "$_msum" | jq -r '.last_status // "error"' 2>/dev/null)
                _mretry=$(hx_sub_auto_retry_at "$_mst")
                if hx_lock; then
                    jq --argjson sum "$_msum" --argjson retry "$_mretry" '
                        .sub_auto = ((.sub_auto // {}) + $sum + {last_trigger:"manual", retry_at:$retry, run_requested:0})' \
                        "$HX_STATE" | hx_state_save || true
                    hx_unlock
                fi
            fi
        fi
        case "$rc" in
            0) hx_log "subscription refresh done"; hx_ok "$REFRESH_JSON" ;;
            1) hx_fail "404 Not Found" "Подписка не найдена" ;;
            3) hx_fail "503 Service Unavailable" "Панель занята, повторите" ;;
            *)
                emsg=$(printf '%s' "$REFRESH_JSON" | jq -r '.error // ""' 2>/dev/null)
                hx_fail "500 Internal Server Error" "${emsg:-Не удалось сохранить состояние}"
                ;;
        esac
        exit 0
        ;;
    subscriptions/auto)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        has_en=$(printf '%s' "$HX_BODY" | jq -r 'has("enabled")' 2>/dev/null)
        has_iv=$(printf '%s' "$HX_BODY" | jq -r 'has("interval")' 2>/dev/null)
        [ "$has_en" = "true" ] || [ "$has_iv" = "true" ] || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        en=""; iv=""
        if [ "$has_en" = "true" ]; then
            en=$(printf '%s' "$HX_BODY" | jq -r 'if (.enabled | type) == "boolean" then (.enabled | tostring) else "bad" end' 2>/dev/null)
            case "$en" in true|false) ;; *) hx_fail "400 Bad Request" "Некорректное значение"; exit 0 ;; esac
        fi
        if [ "$has_iv" = "true" ]; then
            iv=$(printf '%s' "$HX_BODY" | jq -r 'if (.interval | type) == "number" and (.interval == (.interval | floor)) then (.interval | tostring) else "bad" end' 2>/dev/null)
            case "$iv" in 3600|10800|21600|43200|86400) ;; *) hx_fail "400 Bad Request" "Недопустимый интервал"; exit 0 ;; esac
        fi
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        ts=$(now_ts); tmp="$HX_RUN/subauto.$$.json"; save_ok=0
        if jq --argjson ts "$ts" --arg en "$en" --arg iv "$iv" '
            (.sub_auto // {}) as $a |
            (if $en != "" then ($en == "true") else ($a.enabled // false) end) as $newen |
            (if $iv != "" then ($iv | tonumber) else ($a.interval // 21600) end) as $newiv |
            (if ($newen and (($a.enabled // false) == false)) then $ts else ($a.run_requested // 0) end) as $newreq |
            .sub_auto = ($a + {
                enabled: $newen,
                interval: $newiv,
                run_requested: (if $newen then $newreq else 0 end)
            }) | .updated = $ts' "$HX_STATE" > "$tmp" 2>/dev/null \
            && cat "$tmp" | hx_state_save; then
            save_ok=1
        fi
        rm -f "$tmp"
        if [ "$save_ok" != "1" ]; then
            hx_unlock
            hx_fail "500 Internal Server Error" "Не удалось сохранить состояние"
            exit 0
        fi
        newen=$(jq -r '.sub_auto.enabled // false' "$HX_STATE" 2>/dev/null)
        newiv=$(jq -r '.sub_auto.interval // 21600' "$HX_STATE" 2>/dev/null)
        sa_json=$(hx_sub_auto_json)
        hx_unlock
        hx_log "subscription auto settings enabled=$newen interval=$newiv"
        if [ "$newen" = "true" ]; then
            ( /opt/etc/hrenvpn-xray/sub-refresh.sh >/dev/null 2>&1 & )
        fi
        hx_ok "$(jq -cn --argjson sa "$sa_json" '{ok:true, sub_auto:$sa}')"
        exit 0
        ;;
    auto-apply)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        en=$(printf '%s' "$HX_BODY" | jq -r 'if (.enabled | type) == "boolean" then (.enabled | tostring) else "bad" end' 2>/dev/null)
        case "$en" in true|false) ;; *) hx_fail "400 Bad Request" "Некорректное значение"; exit 0 ;; esac
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        ts=$(now_ts); tmp="$HX_RUN/autoapply.$$.json"; save_ok=0
        if jq --argjson ts "$ts" --arg en "$en" '
            (if (.auto_apply | type) == "object" then .auto_apply else {} end) as $a |
            .auto_apply = ($a + {
                enabled: ($en == "true"),
                fail_fp: (if $en == "true" then "" else ($a.fail_fp // "") end),
                fail_ts: (if $en == "true" then 0 else ($a.fail_ts // 0) end)
            }) | .updated = $ts' "$HX_STATE" > "$tmp" 2>/dev/null \
            && cat "$tmp" | hx_state_save; then
            save_ok=1
        fi
        rm -f "$tmp"
        if [ "$save_ok" != "1" ]; then
            hx_unlock
            hx_fail "500 Internal Server Error" "Не удалось сохранить состояние"
            exit 0
        fi
        newen=$(jq -r 'if (.auto_apply | type) == "object" and (.auto_apply | has("enabled")) then ((.auto_apply.enabled == true) | tostring) else "true" end' "$HX_STATE" 2>/dev/null)
        aa_json=$(hx_auto_apply_json)
        hx_unlock
        hx_log "auto-apply settings enabled=$newen"
        if [ "$newen" = "true" ] && [ -x /opt/etc/hrenvpn-xray/auto-apply.sh ]; then
            ( /opt/etc/hrenvpn-xray/auto-apply.sh >/dev/null 2>&1 & )
        fi
        hx_ok "$(jq -cn --argjson aa "$aa_json" '{ok:true, auto_apply:$aa}')"
        exit 0
        ;;
    subscriptions/delete)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        sid=$(printf '%s' "$HX_BODY" | jq -r '.id // ""')
        [ -n "$sid" ] || { hx_fail "400 Bad Request" "Не указан id"; exit 0; }
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        if ! jq -e --arg s "$sid" 'any(.subscriptions[]?; .id == $s)' "$HX_STATE" >/dev/null 2>&1; then
            hx_unlock; hx_fail "404 Not Found" "Подписка не найдена"; exit 0
        fi
        newstate=$(jq -c --arg s "$sid" --argjson ts "$(now_ts)" '
            .subscriptions |= map(select(.id != $s)) |
            (if (.active_sub // "") == $s then .active_server = "" | .active_sub = "" else . end) |
            .updated = $ts' "$HX_STATE")
        printf '%s' "$newstate" | hx_state_save
        hx_unlock
        hx_log "subscription deleted id=$sid"
        hx_ok '{"ok":true}'
        exit 0
        ;;
    apply)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        sid=$(printf '%s' "$HX_BODY" | jq -r '.id // ""')
        [ -n "$sid" ] || { hx_fail "400 Bad Request" "Не указан сервер"; exit 0; }
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        if hx_apply_server "$sid"; then
            running=0; hx_xray_running && running=1
            hx_unlock
            hx_ok "$(jq -cn --argjson running "$running" --argjson ts "$(now_ts)" '{ok:true, running:$running, ts:$ts}')"
        else
            msg="$APPLY_OUT"; hx_unlock
            hx_fail "400 Bad Request" "$msg"
        fi
        exit 0
        ;;
    auto)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        op=$(printf '%s' "$HX_BODY" | jq -r '.op // ""')
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        ts=$(now_ts)
        spawn=0
        case "$op" in
            mode)
                en=$(printf '%s' "$HX_BODY" | jq -r '.enabled // false')
                case "$en" in true|false) ;; *) hx_unlock; hx_fail "400 Bad Request" "Некорректное значение"; exit 0 ;; esac
                ok=1
                if [ "$en" = "true" ]; then
                    jq --argjson ts "$ts" '.auto_select = ((.auto_select // {}) + {enabled:true, run_requested:$ts, last_error:""})' "$HX_STATE" | hx_state_save || ok=0
                    spawn=1
                else
                    jq --argjson ts "$ts" '.auto_select = ((.auto_select // {}) + {enabled:false, run_requested:0})' "$HX_STATE" | hx_state_save || ok=0
                fi
                hx_unlock
                [ "$ok" = "1" ] || { hx_fail "500 Internal Server Error" "Не удалось сохранить состояние"; exit 0; }
                hx_log "auto-select mode enabled=$en"
                ;;
            pick)
                sid=$(printf '%s' "$HX_BODY" | jq -r '.id // ""')
                en=$(printf '%s' "$HX_BODY" | jq -r '.enabled // false')
                case "$en" in true|false) ;; *) hx_unlock; hx_fail "400 Bad Request" "Некорректное значение"; exit 0 ;; esac
                [ -n "$sid" ] || { hx_unlock; hx_fail "400 Bad Request" "Не указан сервер"; exit 0; }
                if ! jq -e --arg id "$sid" 'any(.subscriptions[].servers[]?; .id == $id)' "$HX_STATE" >/dev/null 2>&1; then
                    hx_unlock; hx_fail "404 Not Found" "Сервер не найден"; exit 0
                fi
                ok=1
                if [ "$en" = "true" ]; then
                    jq --arg id "$sid" '.auto_select = ((.auto_select // {}) + {exclude: ((((.auto_select // {}).exclude // []) | map(select(. != $id))))})' "$HX_STATE" | hx_state_save || ok=0
                else
                    jq --arg id "$sid" '.auto_select = ((.auto_select // {}) + {exclude: ((((.auto_select // {}).exclude // []) + [$id]) | unique)})' "$HX_STATE" | hx_state_save || ok=0
                fi
                hx_unlock
                [ "$ok" = "1" ] || { hx_fail "500 Internal Server Error" "Не удалось сохранить состояние"; exit 0; }
                hx_log "auto-select participation id=$sid enabled=$en"
                ;;
            run)
                en=$(jq -r '.auto_select.enabled // false' "$HX_STATE" 2>/dev/null)
                if [ "$en" != "true" ]; then
                    hx_unlock; hx_fail "409 Conflict" "Сначала включите автовыбор"; exit 0
                fi
                ok=1
                jq --argjson ts "$ts" '.auto_select = ((.auto_select // {}) + {run_requested:$ts, last_error:""})' "$HX_STATE" | hx_state_save || ok=0
                spawn=1
                hx_unlock
                [ "$ok" = "1" ] || { hx_fail "500 Internal Server Error" "Не удалось сохранить состояние"; exit 0; }
                hx_log "auto-select run requested"
                ;;
            *)
                hx_unlock
                hx_fail "400 Bad Request" "Неизвестное действие"
                exit 0
                ;;
        esac
        if [ "$spawn" = "1" ]; then
            ( /opt/etc/hrenvpn-xray/auto-select.sh >/dev/null 2>&1 & )
        fi
        hx_ok '{"ok":true}'
        exit 0
        ;;
    xkeen)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        action=$(printf '%s' "$HX_BODY" | jq -r '.action // ""')
        case "$action" in start|stop|restart) ;; *) hx_fail "400 Bad Request" "Неизвестное действие"; exit 0 ;; esac
        if ! hx_lock; then hx_fail "503 Service Unavailable" "Панель занята, повторите"; exit 0; fi
        if hx_xkeen_action "$action"; then
            ok=true
        else
            ok=false
        fi
        running=0; hx_xray_running && running=1
        out="$XKEEN_OUT"
        hx_unlock
        hx_ok "$(jq -cn --arg action "$action" --argjson ok "$ok" --argjson running "$running" --arg out "$out" \
            '{ok:$ok, action:$action, running:$running, output:$out}')"
        exit 0
        ;;
    probe)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        sid=$(printf '%s' "$HX_BODY" | jq -r '.id // ""')
        [ -n "$sid" ] || sid=$(jq -r '.active_server // ""' "$HX_STATE")
        [ -n "$sid" ] || { hx_fail "400 Bad Request" "Сначала выберите активный сервер"; exit 0; }
        if ! jq -e --arg id "$sid" 'any(.subscriptions[].servers[]?; .id == $id)' "$HX_STATE" >/dev/null 2>&1; then
            hx_fail "404 Not Found" "Сервер не найден"; exit 0
        fi
        hx_probe_server "$sid" || true
        hx_ok "$PROBE_JSON"
        exit 0
        ;;
    speedtest)
        [ "$METHOD" = "POST" ] || { hx_fail "405 Method Not Allowed" "Используйте POST"; exit 0; }
        hx_body || { hx_fail "400 Bad Request" "Некорректный запрос"; exit 0; }
        sid=$(printf '%s' "$HX_BODY" | jq -r '.id // ""')
        [ -n "$sid" ] || { hx_fail "400 Bad Request" "Не указан сервер"; exit 0; }
        if ! jq -e --arg id "$sid" 'any(.subscriptions[].servers[]?; .id == $id)' "$HX_STATE" >/dev/null 2>&1; then
            hx_fail "404 Not Found" "Сервер не найден"; exit 0
        fi
        if ! hx_speed_lock_acquire; then
            hx_fail "409 Conflict" "Тест скорости уже выполняется"; exit 0
        fi
        trap 'hx_speed_lock_release' EXIT INT TERM
        hx_speedtest_server "$sid" || true
        hx_ok "$SPEED_JSON"
        exit 0
        ;;
    logs)
        lines=$(printf '%s' "${QUERY_STRING:-}" | tr '&' '\n' | sed -n 's/^lines=//p' | head -n 1 | tr -cd '0-9')
        [ -n "$lines" ] || lines=120
        [ "$lines" -ge 10 ] 2>/dev/null || lines=10
        [ "$lines" -le 400 ] 2>/dev/null || lines=400
        xlog=$(hx_tail_log "$HX_XRAY_LOG" "$lines")
        plog=$(hx_tail_log "$HX_PANEL_LOG" "$lines")
        xexists=false; [ -f "$HX_XRAY_LOG" ] && xexists=true
        hx_ok "$(jq -cn --arg x "$xlog" --arg p "$plog" --argjson xe "$xexists" --arg f "$HX_XRAY_LOG" \
            '{ok:true, xray:$x, panel:$p, xray_file:$f, xray_exists:$xe}')"
        exit 0
        ;;
    *)
        hx_fail "404 Not Found" "Неизвестный метод API"
        exit 0
        ;;
esac
