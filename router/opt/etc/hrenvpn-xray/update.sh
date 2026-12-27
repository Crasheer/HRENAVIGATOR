#!/bin/sh
# hrenvpn-xray: self-update worker for the panel (sources: GitHub repository).
# Usage: update.sh check|auto|install
#   check   - fetch remote VERSION and save the check result in state.json
#   auto    - if auto-update is enabled and due, check and install a newer version
#   install - install the latest main snapshot (manual update; may be pre-locked by API)
set -u

MODE="${1:-auto}"
case "$MODE" in
    check|auto|install) ;;
    *) echo "Usage: $0 [check|auto|install]" >&2; exit 2 ;;
esac

# Drop inherited CGI request variables (they can change PHP-CGI behavior).
unset GATEWAY_INTERFACE SCRIPT_FILENAME PATH_INFO REQUEST_METHOD REQUEST_URI QUERY_STRING \
    CONTENT_TYPE CONTENT_LENGTH REDIRECT_STATUS SERVER_SOFTWARE SERVER_PROTOCOL SERVER_PORT \
    REMOTE_ADDR HTTP_COOKIE HTTP_HOST HTTP_ORIGIN 2>/dev/null || true

. /opt/etc/hrenvpn-xray/lib.sh
. /opt/etc/hrenvpn-xray/ops.sh

UPD_TMP=""
UPD_LOCK=0
cleanup() {
    [ -n "$UPD_TMP" ] && rm -rf "$UPD_TMP" 2>/dev/null || true
    [ "$UPD_LOCK" = "1" ] && hx_app_update_lock_release
}
trap cleanup EXIT INT TERM

upd_log() { hx_log "app-update: $*"; }

upd_state_result() { # $1 status $2 error $3 from $4 to $5 trigger
    _rs="$1"; _re="${2:-}"; _rf="${3:-}"; _rt="${4:-}"; _rtr="${5:-}"
    _rts=$(now_ts)
    _saved=0
    if hx_lock; then
        if jq --argjson ts "$_rts" --arg st "$_rs" --arg err "$_re" --arg from "$_rf" --arg to "$_rt" --arg tr "$_rtr" '
            (.app_update // {}) as $a |
            .app_update = ($a + {
                last_run:$ts,
                last_status:$st,
                last_error:$err,
                last_trigger:$tr,
                last_from:$from,
                last_to:$to
            } + (if $st == "ok" then {available:false, last_check:$ts, remote_version:$to, check_error:""} else {} end))
            | .updated = $ts' "$HX_STATE" | hx_state_save; then
            _saved=1
        fi
        hx_unlock
    fi
    trap cleanup EXIT INT TERM
    [ "$_saved" = "1" ] || upd_log "cannot save update state status=$_rs"
}

upd_download_and_install() { # $1 trigger (auto|manual)
    _trig="$1"
    _from=$(hx_app_version)
    UPD_TMP="/tmp/hrenvpn-update.$$"
    rm -rf "$UPD_TMP" 2>/dev/null || true
    mkdir -p "$UPD_TMP" || { upd_state_result error "Не удалось создать временный каталог" "$_from" "" "$_trig"; return 1; }

    _tgz="$UPD_TMP/repo.tar.gz"
    hx_app_update_lock_touch
    _dl=0
    if command -v curl >/dev/null 2>&1; then
        curl -4 -fsSL --connect-timeout 15 --max-time 180 "$HX_APP_TARBALL_URL" -o "$_tgz" 2>/dev/null && _dl=1
    fi
    if [ "$_dl" != "1" ] && command -v wget >/dev/null 2>&1; then
        wget -4 -q -T 20 -O "$_tgz" "$HX_APP_TARBALL_URL" 2>/dev/null && _dl=1
    fi
    if [ "$_dl" != "1" ]; then
        upd_state_result error "Не удалось скачать архив с GitHub" "$_from" "" "$_trig"
        return 1
    fi
    hx_app_update_lock_touch

    tar -xzf "$_tgz" -C "$UPD_TMP" >/dev/null 2>&1 || {
        upd_state_result error "Не удалось распаковать архив обновления" "$_from" "" "$_trig"
        return 1
    }
    rm -f "$_tgz" 2>/dev/null || true

    _dir=""
    for _d in "$UPD_TMP"/HRENAVIGATOR-*; do
        [ -d "$_d" ] || continue
        if [ -f "$_d/install.sh" ] && [ -f "$_d/VERSION" ] && [ -f "$_d/router/opt/etc/hrenvpn-xray/lib.sh" ]; then
            _dir="$_d"
            break
        fi
    done
    if [ -z "$_dir" ]; then
        upd_state_result error "В архиве нет файлов HRENAVIGATOR" "$_from" "" "$_trig"
        return 1
    fi

    _to=$(tr -d '\r\n' < "$_dir/VERSION" 2>/dev/null | tr -cd 'A-Za-z0-9._+-' | cut -c1-40)
    if ! hx_app_version_valid "$_to"; then
        upd_state_result error "Некорректная версия в архиве обновления" "$_from" "" "$_trig"
        return 1
    fi

    upd_log "installing version=$_to from=$_from trigger=$_trig"
    hx_app_update_lock_touch
    _ilog="$UPD_TMP/install.log"
    sh "$_dir/install.sh" > "$_ilog" 2>&1
    _rc=$?
    hx_app_update_lock_touch
    if [ "$_rc" = "0" ]; then
        _new=$(hx_app_version)
        [ -n "$_new" ] || _new="$_to"
        upd_state_result ok "" "$_from" "$_new" "$_trig"
        upd_log "installed version=$_new from=$_from trigger=$_trig"
        return 0
    fi
    _err=$(tail -n 8 "$_ilog" 2>/dev/null | hx_strip_ansi | tr '\r\n\t' '   ' | sed 's/  */ /g' | cut -c1-300)
    [ -n "$_err" ] || _err="install.sh exited with code $_rc"
    upd_state_result error "$_err" "$_from" "$_to" "$_trig"
    upd_log "install failed rc=$_rc version=$_to from=$_from trigger=$_trig"
    return 1
}

case "$MODE" in
    check)
        if ! hx_app_update_lock_acquire check; then
            upd_log "check skipped: busy"
            exit 0
        fi
        UPD_LOCK=1
        hx_app_update_check; _crc=$?
        # hx_lock inside the check replaces the EXIT trap with hx_unlock; restore our cleanup.
        trap cleanup EXIT INT TERM
        if [ "$_crc" = "0" ]; then
            upd_log "check ok local=$(hx_app_version) remote=$(jq -r '.app_update.remote_version // ""' "$HX_STATE" 2>/dev/null) available=$(jq -r '.app_update.available // false' "$HX_STATE" 2>/dev/null)"
            exit 0
        fi
        upd_log "check failed: ${APP_UPDATE_ERR:-unknown}"
        exit 1
        ;;
    auto)
        hx_app_update_due || exit 0
        if ! hx_app_update_lock_acquire auto; then
            exit 0
        fi
        UPD_LOCK=1
        hx_app_update_due || exit 0
        hx_app_update_check; _crc=$?
        trap cleanup EXIT INT TERM
        if [ "$_crc" != "0" ]; then
            upd_log "auto check failed: ${APP_UPDATE_ERR:-unknown}"
            exit 0
        fi
        if [ "$(jq -r '.app_update.available // false' "$HX_STATE" 2>/dev/null)" != "true" ]; then
            upd_log "auto check: up-to-date local=$(hx_app_version) remote=$(jq -r '.app_update.remote_version // ""' "$HX_STATE" 2>/dev/null)"
            exit 0
        fi
        upd_download_and_install auto
        exit $?
        ;;
    install)
        if [ "${HX_UPDATE_LOCK_HELD:-0}" = "1" ]; then
            UPD_LOCK=1
            hx_app_update_lock_touch
            [ -d "$HX_APP_UPDATE_LOCK" ] && printf '%s' manual > "$HX_APP_UPDATE_LOCK/kind" 2>/dev/null || true
        else
            if ! hx_app_update_lock_acquire manual; then
                upd_log "manual update skipped: busy"
                exit 0
            fi
            UPD_LOCK=1
        fi
        upd_download_and_install manual
        exit $?
        ;;
esac
