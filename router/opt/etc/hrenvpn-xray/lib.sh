#!/bin/sh
# hrenvpn-xray: backend helpers for the router panel.
# Sourced by api.sh (CGI). BusyBox ash + jq + curl + awk only.

export PATH="/opt/sbin:/opt/bin:/opt/usr/sbin:/opt/usr/bin:/sbin:/bin:/usr/sbin:/usr/bin"

HX_DIR="/opt/etc/hrenvpn-xray"
HX_STATE="$HX_DIR/state.json"
HX_PANEL_CONF="$HX_DIR/panel.conf"
HX_NDM_AUTH_URL="http://192.168.1.1/auth"
HX_WWW="$HX_DIR/www"
HX_LOG_DIR="/opt/var/log/hrenvpn-xray"
HX_PANEL_LOG="$HX_LOG_DIR/panel.log"
HX_XRAY_LOG="/opt/var/log/xray/error.log"
HX_RUN="/tmp/hrenvpn-xray"
HX_SESS_DIR="$HX_RUN/sessions"
HX_LOCK="$HX_RUN/state.lock"
HX_LOGIN_LOCK="$HX_RUN/login.lock"
HX_LOCK_STALE=45

# Panel login is verified by NDMS. NDMS locks an IP out after 5 failed logins
# (15 min lockout, 3 min observation window); keep the panel below that limit.
HX_LOGIN_MAX_FAILS=3
HX_LOGIN_WINDOW=600
HX_LOGIN_MAX_AGE=20

HX_PHP_CGI="/opt/bin/php8-cgi"
HX_NDM_AUTH_PHP="$HX_DIR/ndm_auth.php"
HX_XRAY_BIN="/opt/sbin/xray"
HX_XRAY_CFG="/opt/etc/xray/configs"
HX_OUTBOUNDS="$HX_XRAY_CFG/04_outbounds.json"
HX_AUTO_CFG="$HX_XRAY_CFG/07_hx_auto.json"
# XKeen init script differs between versions: modern XKeen uses S24xray,
# the older/light bundle uses S99xkeen.
HX_XKEEN_INIT="/opt/etc/init.d/S99xkeen"
if [ -f "/opt/etc/xray/light-bundle" ] && [ -x "/opt/etc/init.d/S99xkeen" ]; then
    HX_XKEEN_INIT="/opt/etc/init.d/S99xkeen"
elif [ -x "/opt/etc/init.d/S24xray" ]; then
    HX_XKEEN_INIT="/opt/etc/init.d/S24xray"
fi
HX_NDMC="/bin/ndmc"
HX_BACKUPS="$HX_DIR/backups"
HX_SUB_UA="HrenVPN-XRay-Panel/1.0"
HX_SUB_AUTO_UA="Happ/3.1.0"
HX_HEARTBEAT_URL="${HX_HEARTBEAT_URL:-https://panel.hrenvpn.com/api/router/heartbeat}"
HX_HWID_FILE="$HX_DIR/router_hwid"
HX_DEVICE_MODEL="Netcraze Ultra"
HX_DEVICE_OS="KeeneticOS"
HX_VERSION_FILE="$HX_DIR/VERSION"

# Self-update source (public GitHub repository).
HX_APP_REPO="Crasheer/HRENAVIGATOR"
HX_APP_BRANCH="main"
HX_APP_VERSION_URL="https://raw.githubusercontent.com/$HX_APP_REPO/$HX_APP_BRANCH/VERSION"
HX_APP_TARBALL_URL="https://github.com/$HX_APP_REPO/archive/refs/heads/$HX_APP_BRANCH.tar.gz"
HX_APP_UPDATE_LOCK="$HX_RUN/app-update.lock"
HX_APP_UPDATE_STALE="${HX_APP_UPDATE_STALE:-900}"

# Xray core updates (official XTLS/Xray-core releases + HRENAVIGATOR light bundles).
HX_XRAY_RELEASES_URL="https://github.com/XTLS/Xray-core/releases/latest"
HX_XRAY_ZIP_BASE="https://github.com/XTLS/Xray-core/releases/download"
HX_XRAY_RAW_BASE="https://raw.githubusercontent.com/$HX_APP_REPO/$HX_APP_BRANCH"
HX_XRAY_UPDATE_LOCK="$HX_RUN/xray-update.lock"
HX_XRAY_UPDATE_STALE="${HX_XRAY_UPDATE_STALE:-900}"

mkdir -p "$HX_RUN" "$HX_SESS_DIR" "$HX_LOG_DIR" "$HX_BACKUPS" 2>/dev/null
chmod 700 "$HX_RUN" "$HX_SESS_DIR" 2>/dev/null

# NDMS CLI. lighttpd CGI inherits Entware's LD_LIBRARY_PATH, which makes the
# system /bin/ndmc fail with "initialization failure"; drop it in a subshell.
hx_ndmc() {
    if [ -x "$HX_NDMC" ]; then
        ( unset LD_LIBRARY_PATH; "$HX_NDMC" "$@" )
    else
        ( unset LD_LIBRARY_PATH; ndmc "$@" )
    fi
}

hx_log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$HX_PANEL_LOG" 2>/dev/null
    if [ -f "$HX_PANEL_LOG" ]; then
        sz=$(wc -c < "$HX_PANEL_LOG" 2>/dev/null || echo 0)
        if [ "$sz" -gt 524288 ]; then
            tail -c 262144 "$HX_PANEL_LOG" > "$HX_PANEL_LOG.tmp" 2>/dev/null && mv "$HX_PANEL_LOG.tmp" "$HX_PANEL_LOG"
        fi
    fi
}

hx_app_version() {
    _ver=""
    if [ -f "$HX_VERSION_FILE" ]; then
        _ver=$(tr -d '\r\n' < "$HX_VERSION_FILE" 2>/dev/null | tr -cd 'A-Za-z0-9._+-' | cut -c1-40)
    fi
    [ -n "$_ver" ] || _ver="0.0.0"
    printf '%s' "$_ver"
}

rand_hex() { # $1 = length; alphanumeric token from /dev/urandom
    dd if=/dev/urandom bs=1 count=48 2>/dev/null | base64 | tr -dc 'A-Za-z0-9' | cut -c1-"${1:-16}"
}

hx_router_hwid() {
    if [ -s "$HX_HWID_FILE" ]; then
        tr -d '\r\n' < "$HX_HWID_FILE" 2>/dev/null
        return 0
    fi
    hw="hxrouter-$(rand_hex 32)"
    [ "${#hw}" -ge 16 ] || hw="hxrouter-$(date +%s)-$$"
    (umask 077; printf '%s\n' "$hw" > "$HX_HWID_FILE" 2>/dev/null) || true
    chmod 600 "$HX_HWID_FILE" 2>/dev/null || true
    printf '%s' "$hw"
}

hx_router_os_version() {
    ver=$(hx_ndmc -c "show version" 2>/dev/null | awk '/release:/{print $2; exit}')
    [ -n "$ver" ] || ver="unknown"
    printf '%s' "$ver"
}

now_ts() { date '+%s'; }

# ---------------------------------------------------------------- locking

hx_lock() {
    i=0
    while ! mkdir "$HX_LOCK" 2>/dev/null; do
        # stale lock cleanup
        if [ -f "$HX_LOCK/ts" ]; then
            ts=$(cat "$HX_LOCK/ts" 2>/dev/null || echo 0)
            cur=$(now_ts)
            if [ $((cur - ts)) -gt "$HX_LOCK_STALE" ]; then
                rm -rf "$HX_LOCK" 2>/dev/null
                continue
            fi
        fi
        i=$((i + 1))
        [ "$i" -gt 100 ] && { hx_log "lock timeout"; return 1; }
        sleep 0.1 2>/dev/null || sleep 1
    done
    now_ts > "$HX_LOCK/ts"
    HX_LOCK_HELD=1
    trap 'hx_unlock' EXIT INT TERM
}

hx_unlock() {
    if [ "${HX_LOCK_HELD:-0}" = "1" ]; then
        rm -rf "$HX_LOCK" 2>/dev/null
        HX_LOCK_HELD=0
    fi
}

# ---------------------------------------------------------------- state

hx_state_init() {
    if [ ! -s "$HX_STATE" ]; then
        jq -n '{version:1,next_id:1,active_server:"",subscriptions:[],updated:0}' > "$HX_STATE.tmp" \
            && chmod 600 "$HX_STATE.tmp" && mv "$HX_STATE.tmp" "$HX_STATE"
    fi
}

hx_state_save() { # stdin -> state.json (atomic)
    tmp="$HX_STATE.tmp.$$"
    cat > "$tmp" || { rm -f "$tmp"; return 1; }
    if ! jq -e 'type=="object" and (.subscriptions|type=="array")' "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        return 1
    fi
    chmod 600 "$tmp"
    mv "$tmp" "$HX_STATE"
}

# ---------------------------------------------------------------- auth (NDMS)

# Verify router web-panel credentials against NDMS /auth. The protocol details
# (x-ndw4-interactive Argon2id/SHA3-512 HMAC with x-ndw2 fallback) live in
# ndm_auth.php; the password is passed over stdin only, never logged or saved.
# Returns: 0 = credentials accepted, 1 = rejected, 2 = NDMS unavailable.
hx_ndm_auth_verify() { # $1 login $2 password
    _login="$1"; _pass="$2"
    [ -n "$_login" ] && [ -n "$_pass" ] || return 1
    [ -x "$HX_PHP_CGI" ] && [ -r "$HX_NDM_AUTH_PHP" ] || return 2
    # Pass credentials to jq via environment (not argv) and to PHP via stdin.
    _payload=$(HX_L="$_login" HX_P="$_pass" HX_U="$HX_NDM_AUTH_URL" \
        jq -cn '{login:env.HX_L, password:env.HX_P, url:env.HX_U}' 2>/dev/null) || return 2
    # CGI environment inherited from lighttpd breaks PHP-CGI; clear it.
    printf '%s' "$_payload" | /opt/bin/env -i PATH="/opt/bin:/opt/sbin:/usr/bin:/bin:/usr/sbin:/sbin" \
        "$HX_PHP_CGI" -q -f "$HX_NDM_AUTH_PHP" >/dev/null 2>&1
    _rc=$?
    unset _login _pass _payload
    case "$_rc" in
        0) return 0 ;;
        1) return 1 ;;
        *) return 2 ;;
    esac
}

hx_client_ip() {
    printf '%s' "${REMOTE_ADDR:-unknown}" | tr -cd '0-9a-fA-F.:'
}

hx_session_create() { # $1 login
    tok=$(rand_hex 24)
    cur=$(now_ts)
    exp=$((cur + 604800))
    ip=$(hx_client_ip)
    user=$(printf '%s' "${1:-admin}" | tr -d '\r\n')
    # opportunistic cleanup of expired sessions
    for f in "$HX_SESS_DIR"/*; do
        [ -f "$f" ] || continue
        e=$(cut -d' ' -f1 "$f" 2>/dev/null || echo 0)
        [ "$e" -lt "$cur" ] 2>/dev/null && rm -f "$f"
    done
    umask 077
    printf '%s %s %s\n' "$exp" "$ip" "$user" > "$HX_SESS_DIR/$tok"
    chmod 600 "$HX_SESS_DIR/$tok"
    SESSION_TOKEN="$tok"
}

hx_session_token() {
    printf '%s' "${HTTP_COOKIE:-}" | tr ';' '\n' | sed -n 's/^[[:space:]]*hx_session=//p' | head -n 1 | tr -cd 'A-Za-z0-9'
}

hx_session_valid() {
    HX_SESSION_USER=""
    tok=$(hx_session_token)
    [ -n "$tok" ] || return 1
    case "$tok" in *[!A-Za-z0-9]*) return 1 ;; esac
    f="$HX_SESS_DIR/$tok"
    [ -f "$f" ] || return 1
    exp=$(cut -d' ' -f1 "$f" 2>/dev/null || echo 0)
    ip=$(cut -d' ' -f2 "$f" 2>/dev/null || echo "")
    cur=$(now_ts)
    [ "$exp" -gt "$cur" ] 2>/dev/null || return 1
    [ "$ip" = "$(hx_client_ip)" ] || return 1
    HX_SESSION_TOKEN="$tok"
    HX_SESSION_USER=$(cut -d' ' -f3- "$f" 2>/dev/null)
    [ -n "$HX_SESSION_USER" ] || HX_SESSION_USER="admin"
    return 0
}

hx_session_destroy() {
    tok=$(hx_session_token)
    case "$tok" in
        ''|*[!A-Za-z0-9]*) return 0 ;;
    esac
    rm -f "$HX_SESS_DIR/$tok"
}

# login throttling: serialize attempts and allow at most HX_LOGIN_MAX_FAILS
# failures per IP inside HX_LOGIN_WINDOW seconds (kept below NDMS lockout).
hx_login_throttle_file() { printf '%s/login.%s' "$HX_RUN" "$(printf '%s' "$(hx_client_ip)" | sha256sum | cut -c1-16)"; }

hx_login_lock() {
    i=0
    while ! mkdir "$HX_LOGIN_LOCK" 2>/dev/null; do
        if [ -f "$HX_LOGIN_LOCK/ts" ]; then
            ts=$(cat "$HX_LOGIN_LOCK/ts" 2>/dev/null || echo 0)
            cur=$(now_ts)
            if [ $((cur - ts)) -gt "$HX_LOGIN_MAX_AGE" ] 2>/dev/null; then
                rm -rf "$HX_LOGIN_LOCK" 2>/dev/null
                continue
            fi
        fi
        i=$((i + 1))
        [ "$i" -gt 20 ] && return 1
        sleep 0.1 2>/dev/null || sleep 1
    done
    now_ts > "$HX_LOGIN_LOCK/ts" 2>/dev/null
    return 0
}

hx_login_unlock() { rm -rf "$HX_LOGIN_LOCK" 2>/dev/null; }

hx_login_blocked() {
    f=$(hx_login_throttle_file)
    [ -f "$f" ] || return 1
    read -r cnt last < "$f" 2>/dev/null || return 1
    cur=$(now_ts)
    if [ $((cur - last)) -gt "$HX_LOGIN_WINDOW" ] 2>/dev/null; then
        rm -f "$f"; return 1
    fi
    [ "$cnt" -ge "$HX_LOGIN_MAX_FAILS" ] 2>/dev/null
}

hx_login_fail() {
    f=$(hx_login_throttle_file)
    cur=$(now_ts)
    cnt=0; last=0
    [ -f "$f" ] && read -r cnt last < "$f" 2>/dev/null
    [ $((cur - last)) -gt "$HX_LOGIN_WINDOW" ] 2>/dev/null && cnt=0
    printf '%s %s\n' "$((cnt + 1))" "$cur" > "$f"
}

hx_login_reset() { rm -f "$(hx_login_throttle_file)"; }

# ---------------------------------------------------------------- xray process helpers

hx_xray_pid() { pidof xray 2>/dev/null | awk '{print $1}'; }

hx_xray_running() { [ -n "$(hx_xray_pid)" ]; }

hx_port_listening() { # $1 port
    netstat -tuln 2>/dev/null | awk -v p=":$1" '$0 ~ /LISTEN/ && index($0, p) {found=1} END{exit !found}'
}

hx_xkeen() { # $1 action
    [ -x "$HX_XKEEN_INIT" ] || return 1
    "$HX_XKEEN_INIT" "$1" >/dev/null 2>&1
}
