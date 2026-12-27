#!/bin/sh
# HRENAVIGATOR Xray-core update worker.
# Usage: update-xray.sh check|install
#   check   - resolve current/latest/target Xray versions and store status in state.json
#   install - download, validate, backup, install and activate the target Xray core
set -u

MODE="${1:-check}"
case "$MODE" in
    check|install) ;;
    *) echo "Usage: $0 [check|install]" >&2; exit 2 ;;
esac

unset GATEWAY_INTERFACE SCRIPT_FILENAME PATH_INFO REQUEST_METHOD REQUEST_URI QUERY_STRING \
    CONTENT_TYPE CONTENT_LENGTH REDIRECT_STATUS SERVER_SOFTWARE SERVER_PROTOCOL SERVER_PORT \
    REMOTE_ADDR HTTP_COOKIE HTTP_HOST HTTP_ORIGIN 2>/dev/null || true

. /opt/etc/hrenvpn-xray/lib.sh
. /opt/etc/hrenvpn-xray/ops.sh

UPD_TMP=""
UPD_LOCK=0
cleanup() {
    [ -n "$UPD_TMP" ] && rm -rf "$UPD_TMP" 2>/dev/null || true
    if [ "$UPD_LOCK" = "1" ]; then
        hx_xray_update_lock_release
        UPD_LOCK=0
    fi
}
trap cleanup EXIT INT TERM

xlog() { hx_log "xray-update: $*"; }

state_result() { # $1 status $2 error $3 from $4 to $5 source $6 backup
    _xst="$1"; _xer="${2:-}"; _xfr="${3:-}"; _xto="${4:-}"; _xsrc="${5:-}"; _xbk="${6:-}"
    _xts=$(now_ts)
    _xsaved=0
    if hx_lock; then
        if jq --argjson ts "$_xts" --arg st "$_xst" --arg err "$_xer" \
            --arg from "$_xfr" --arg to "$_xto" --arg src "$_xsrc" --arg bk "$_xbk" '
            (.xray_update // {}) as $x |
            .xray_update = ($x + {
                last_run:$ts, last_status:$st, last_error:$err,
                last_from:$from, last_to:$to, last_source:$src, backup:$bk
            } + (if $st == "ok" then
                    {available:false, target_version:$to, last_check:$ts, check_error:""}
                 else {} end)) |
            .updated = $ts' "$HX_STATE" > "$HX_RUN/xrayupd-state.$$" 2>/dev/null; then
            if cat "$HX_RUN/xrayupd-state.$$" | hx_state_save; then
                _xsaved=1
            fi
        fi
        rm -f "$HX_RUN/xrayupd-state.$$" 2>/dev/null || true
        hx_unlock
    fi
    trap cleanup EXIT INT TERM
    [ "$_xsaved" = "1" ] || xlog "cannot save state status=$_xst"
}

XUP_FROM=""
XUP_TO=""
XUP_SRC=""
XUP_BACKUP=""

xray_fail() { # $1 = user-facing error
    state_result error "$1" "$XUP_FROM" "$XUP_TO" "$XUP_SRC" "$XUP_BACKUP"
    xlog "install failed: $1"
    exit 1
}

xray_rollback() {
    [ -n "$XUP_BACKUP" ] && [ -f "$XUP_BACKUP/xray" ] || return 1
    cp -p "$XUP_BACKUP/xray" "$HX_XRAY_BIN" 2>/dev/null || cp "$XUP_BACKUP/xray" "$HX_XRAY_BIN" 2>/dev/null || true
    chmod 755 "$HX_XRAY_BIN" 2>/dev/null || true
    if [ -f "$XUP_BACKUP/04_outbounds.json" ]; then
        cp -p "$XUP_BACKUP/04_outbounds.json" "$HX_XRAY_CFG/04_outbounds.json" 2>/dev/null || true
        chmod 644 "$HX_XRAY_CFG/04_outbounds.json" 2>/dev/null || true
    fi
    if [ -f "$XUP_BACKUP/xray-version" ]; then
        cp -p "$XUP_BACKUP/xray-version" "$HX_DIR/xray-version" 2>/dev/null || true
    else
        rm -f "$HX_DIR/xray-version" 2>/dev/null || true
    fi
    [ -x "$HX_XKEEN_INIT" ] && "$HX_XKEEN_INIT" restart >/dev/null 2>&1 || true
}

case "$MODE" in
    check)
        if ! hx_xray_update_lock_acquire check; then
            exit 0
        fi
        UPD_LOCK=1
        hx_xray_update_check
        _crc=$?
        trap cleanup EXIT INT TERM
        UPD_LOCK=0
        hx_xray_update_lock_release
        if [ "$_crc" = "0" ]; then
            _xj=$(hx_xray_update_json)
            xlog "check local=$(printf '%s' "$_xj" | jq -r '.local_version // ""' 2>/dev/null) target=$(printf '%s' "$_xj" | jq -r '.target_version // ""' 2>/dev/null) latest=$(printf '%s' "$_xj" | jq -r '.latest_version // ""' 2>/dev/null) source=$(printf '%s' "$_xj" | jq -r '.source // ""' 2>/dev/null) available=$(printf '%s' "$_xj" | jq -r '.available // false' 2>/dev/null)"
            exit 0
        fi
        xlog "check failed: ${XRAY_UPDATE_ERR:-unknown}"
        exit 1
        ;;
    install)
        if [ "${HX_XRAY_UPDATE_LOCK_HELD:-0}" = "1" ]; then
            UPD_LOCK=1
            hx_xray_update_lock_touch
            [ -d "$HX_XRAY_UPDATE_LOCK" ] && printf '%s' manual > "$HX_XRAY_UPDATE_LOCK/kind" 2>/dev/null || true
        else
            if ! hx_xray_update_lock_acquire manual; then
                exit 0
            fi
            UPD_LOCK=1
        fi

        XUP_FROM=$(hx_xray_version_num 2>/dev/null || true)
        if ! hx_xray_update_pick; then
            state_result error "${XRAY_UPDATE_ERR:-Не удалось определить версию Xray}" "$XUP_FROM" "" "" ""
            xlog "install failed: ${XRAY_UPDATE_ERR:-pick error}"
            exit 1
        fi
        XUP_TO="$XRAY_PICK_TARGET"
        XUP_SRC="$XRAY_PICK_SOURCE"
        _xarch="$XRAY_PICK_ARCH"

        if [ -n "$XUP_FROM" ] && ! hx_xray_ver_gt "$XUP_TO" "$XUP_FROM"; then
            state_result ok "" "$XUP_FROM" "$XUP_FROM" "$XUP_SRC" ""
            xlog "up-to-date current=$XUP_FROM target=$XUP_TO source=$XUP_SRC"
            exit 0
        fi

        UPD_TMP="/tmp/hrenvpn-xray-update.$$"
        rm -rf "$UPD_TMP" 2>/dev/null || true
        mkdir -p "$UPD_TMP/cfg" "$UPD_TMP/unpack" || xray_fail "Не удалось создать временный каталог"
        hx_xray_update_lock_touch
        xlog "installing target=$XUP_TO from=$XUP_FROM source=$XUP_SRC arch=$_xarch"

        if [ "$XUP_SRC" = "official" ]; then
            case "$_xarch" in
                mipsel) _xasset="mips32le" ;;
                aarch64) _xasset="arm64-v8a" ;;
                *) xray_fail "Неподдерживаемая архитектура: ${_xarch:-unknown}" ;;
            esac
            _xurl="$HX_XRAY_ZIP_BASE/v$XUP_TO/Xray-linux-${_xasset}.zip"
            _xzip="$UPD_TMP/xray.zip"
            _xdl=0
            if command -v curl >/dev/null 2>&1; then
                curl -4 -fsSL --connect-timeout 15 --max-time 240 "$_xurl" -o "$_xzip" 2>/dev/null && _xdl=1
            fi
            if [ "$_xdl" != "1" ] && command -v wget >/dev/null 2>&1; then
                wget -4 -q -T 30 -O "$_xzip" "$_xurl" 2>/dev/null && _xdl=1
            fi
            [ "$_xdl" = "1" ] || xray_fail "Не удалось скачать Xray $XUP_TO с GitHub"
            command -v unzip >/dev/null 2>&1 || xray_fail "Не найден unzip для распаковки Xray"
            hx_xray_update_lock_touch
            unzip -q -o "$_xzip" -d "$UPD_TMP/unpack" >/dev/null 2>&1 || xray_fail "Не удалось распаковать архив Xray"
            _xcand="$UPD_TMP/unpack/xray"
            [ -f "$_xcand" ] || xray_fail "В архиве Xray нет бинарника xray"
        else
            _xlight_path="light/opt/sbin/xray"
            [ "$_xarch" = "aarch64" ] && _xlight_path="light-arm64/opt/sbin/xray"
            _xurl="$HX_XRAY_RAW_BASE/$_xlight_path"
            _xcand="$UPD_TMP/xray"
            _xdl=0
            if command -v curl >/dev/null 2>&1; then
                curl -4 -fsSL --connect-timeout 15 --max-time 180 "$_xurl" -o "$_xcand" 2>/dev/null && _xdl=1
            fi
            if [ "$_xdl" != "1" ] && command -v wget >/dev/null 2>&1; then
                wget -4 -q -T 30 -O "$_xcand" "$_xurl" 2>/dev/null && _xdl=1
            fi
            [ "$_xdl" = "1" ] || xray_fail "Не удалось скачать облегчённую сборку Xray"
        fi
        hx_xray_update_lock_touch
        chmod 755 "$_xcand" 2>/dev/null || xray_fail "Не удалось сделать бинарник Xray исполняемым"
        _xcver=$("$_xcand" version 2>/dev/null | head -n 1 | awk '{print $2; exit}' | sed 's/^v//')
        if [ "$_xcver" != "$XUP_TO" ]; then
            xray_fail "Скачан неверный Xray (${_xcver:-unknown}), ожидался $XUP_TO"
        fi

        # Prepare and test a copy of the current configs with the candidate binary.
        # Old Xray configs may still contain VLESS settings.vnext; Xray 26.12.22+
        # requires flat settings, so convert that single-user form automatically.
        cp "$HX_XRAY_CFG"/*.json "$UPD_TMP/cfg/" 2>/dev/null || xray_fail "Не удалось скопировать конфигурацию Xray"
        _xob="$UPD_TMP/cfg/04_outbounds.json"
        if [ -f "$_xob" ] && jq -e 'any(.outbounds[]?; (.protocol // "") == "vless" and ((.settings.vnext // null) != null))' "$_xob" >/dev/null 2>&1; then
            if ! jq -c '
                .outbounds = ((.outbounds // []) | map(
                    if (.protocol // "") == "vless"
                        and ((.settings.vnext // null) | type) == "array"
                        and ((.settings.vnext // []) | length) > 0 then
                        . as $o |
                        ($o.settings.vnext[0]) as $v |
                        (($v.users // [])[0] // {}) as $u |
                        $o + {settings: ({
                            address: ($v.address // ""),
                            port: ($v.port // 0),
                            id: ($u.id // $v.id // ""),
                            encryption: ($u.encryption // "none")
                        } + (if (($u.flow // "") != "") then {flow: $u.flow} else {} end)
                          + (if ($u.level != null) then {level: $u.level} else {} end))}
                    else . end
                ))
            ' "$_xob" > "$UPD_TMP/cfg/04_outbounds.flat.json" 2>/dev/null; then
                xray_fail "Не удалось преобразовать старый формат VLESS outbound"
            fi
            mv -f "$UPD_TMP/cfg/04_outbounds.flat.json" "$_xob" || xray_fail "Не удалось подготовить 04_outbounds.json"
        fi
        if ! "$_xcand" run -test -confdir "$UPD_TMP/cfg" > "$UPD_TMP/test.log" 2>&1; then
            _xtmsg=$(tail -n 4 "$UPD_TMP/test.log" 2>/dev/null | hx_strip_ansi | tr '\r\n' ' ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-300)
            xray_fail "Новый Xray не прошёл проверку конфигурации${_xtmsg:+: $_xtmsg}"
        fi

        _xnewkb=$(wc -c < "$_xcand" 2>/dev/null | awk '{print int($1/1024)}')
        _xoldkb=$(wc -c < "$HX_XRAY_BIN" 2>/dev/null | awk '{print int($1/1024)}')
        case "$_xnewkb" in ''|*[!0-9]*) _xnewkb=0 ;; esac
        case "$_xoldkb" in ''|*[!0-9]*) _xoldkb=0 ;; esac
        _xfreekb=$(df -Pk /opt 2>/dev/null | awk 'NR==2 {print $4}')
        case "$_xfreekb" in ''|*[!0-9]*) _xfreekb=0 ;; esac
        _xstamp=$(date '+%Y%m%d-%H%M%S')
        if [ "$_xfreekb" -ge $((_xoldkb + _xnewkb + 5000)) ]; then
            XUP_BACKUP="$HX_BACKUPS/xray-${XUP_FROM:-unknown}-${_xstamp}"
        else
            XUP_BACKUP="$HX_RUN/backups/xray-${XUP_FROM:-unknown}-${_xstamp}"
        fi
        mkdir -p "$XUP_BACKUP" 2>/dev/null || { XUP_BACKUP=""; xray_fail "Не удалось создать каталог резервной копии Xray"; }
        chmod 700 "$XUP_BACKUP" 2>/dev/null || true
        cp -p "$HX_XRAY_BIN" "$XUP_BACKUP/xray" 2>/dev/null || cp "$HX_XRAY_BIN" "$XUP_BACKUP/xray" 2>/dev/null || {
            XUP_BACKUP=""
            xray_fail "Не удалось сохранить резервную копию Xray"
        }
        [ -f "$HX_XRAY_CFG/04_outbounds.json" ] && cp -p "$HX_XRAY_CFG/04_outbounds.json" "$XUP_BACKUP/04_outbounds.json" 2>/dev/null || true
        [ -f "$HX_DIR/xray-version" ] && cp -p "$HX_DIR/xray-version" "$XUP_BACKUP/xray-version" 2>/dev/null || true
        hx_xray_update_lock_touch

        if ! rm -f "$HX_XRAY_BIN" 2>/dev/null || ! cp "$_xcand" "$HX_XRAY_BIN.new" 2>/dev/null \
            || ! chmod 755 "$HX_XRAY_BIN.new" 2>/dev/null || ! mv -f "$HX_XRAY_BIN.new" "$HX_XRAY_BIN" 2>/dev/null; then
            rm -f "$HX_XRAY_BIN.new" 2>/dev/null || true
            xray_rollback
            xray_fail "Не удалось установить новый бинарник Xray; выполнен откат"
        fi
        if [ -f "$UPD_TMP/cfg/04_outbounds.json" ]; then
            if ! cp "$UPD_TMP/cfg/04_outbounds.json" "$HX_XRAY_CFG/04_outbounds.json.new" 2>/dev/null \
                || ! chmod 644 "$HX_XRAY_CFG/04_outbounds.json.new" 2>/dev/null \
                || ! mv -f "$HX_XRAY_CFG/04_outbounds.json.new" "$HX_XRAY_CFG/04_outbounds.json" 2>/dev/null; then
                rm -f "$HX_XRAY_CFG/04_outbounds.json.new" 2>/dev/null || true
                xray_rollback
                xray_fail "Не удалось обновить 04_outbounds.json; выполнен откат"
            fi
        fi
        if ! printf '%s\n' "$XUP_TO" > "$HX_DIR/xray-version.new" 2>/dev/null \
            || ! chmod 644 "$HX_DIR/xray-version.new" 2>/dev/null \
            || ! mv -f "$HX_DIR/xray-version.new" "$HX_DIR/xray-version" 2>/dev/null; then
            rm -f "$HX_DIR/xray-version.new" 2>/dev/null || true
            xray_rollback
            xray_fail "Не удалось сохранить версию Xray; выполнен откат"
        fi

        [ -x "$HX_XKEEN_INIT" ] || {
            xray_rollback
            xray_fail "Не найден init-скрипт XKeen"
        }
        # Capture restart output through a regular file, never a pipe: the
        # daemonized Xray inherits stdout/stderr and would keep a pipe open,
        # hanging command substitution forever and preventing state save.
        _xrestart_log="$UPD_TMP/xkeen-restart.log"
        "$HX_XKEEN_INIT" restart >"$_xrestart_log" 2>&1
        _xrestart_out=$(cat "$_xrestart_log" 2>/dev/null)
        _xready=0
        _xi=0
        while [ "$_xi" -lt 30 ]; do
            if hx_xray_running && hx_port_listening 1181; then
                _xready=1
                break
            fi
            sleep 0.5 2>/dev/null || sleep 1
            _xi=$((_xi + 1))
        done
        if [ "$_xready" != "1" ]; then
            _xrmsg=$(printf '%s' "$_xrestart_out" | hx_strip_ansi | tr '\r\n' ' ' | sed -E 's/[A-Za-z0-9_+\/=-]{24,}/<redacted>/g' | cut -c1-220)
            xray_rollback
            xray_fail "Xray не запустился после обновления${_xrmsg:+: $_xrmsg}; выполнен откат"
        fi

        state_result ok "" "$XUP_FROM" "$XUP_TO" "$XUP_SRC" "$XUP_BACKUP"
        xlog "installed Xray $XUP_TO from=$XUP_FROM target=$XUP_TO source=$XUP_SRC backup=$XUP_BACKUP"
        exit 0
        ;;
esac
