#!/bin/sh
# HRENAVIGATOR installer for Keenetic routers with Entware and XKeen.
# One-liner (SSH as root):
#   curl -fsSL https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install.sh | sh
# Or from a local checkout: sh install.sh
set -u
export PATH="/opt/bin:/opt/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

DEST="/opt/etc/hrenvpn-xray"
INIT_DST="/opt/etc/init.d/S99hrenvpn-xray"
LOGDIR="/opt/var/log/hrenvpn-xray"
RUN_DIR="/tmp/hrenvpn-xray"
XRAY_CFG="/opt/etc/xray/configs"
XRAY_BIN="/opt/sbin/xray"
XKEEN_INIT=""
LIGHTTPD="/opt/sbin/lighttpd"
PHP_CGI="/opt/bin/php8-cgi"
JQ="/opt/bin/jq"
CURL="/opt/bin/curl"
HEALTH_SOCKS_PORT=1182
CRON_DIR="/opt/var/spool/cron/crontabs"
CRON_FILE="$CRON_DIR/root"

say() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

HX_TMP_SRC=""
HX_BACKUP_READY=0
rollback_on_error() {
    rc=$?
    if [ -n "$HX_TMP_SRC" ] && [ -d "$HX_TMP_SRC" ]; then
        rm -rf "$HX_TMP_SRC" 2>/dev/null || true
    fi
    if [ "$rc" != "0" ] && [ "$HX_BACKUP_READY" = "1" ]; then
        printf 'Install failed. Code backup (if any): %s\n' "${BACKUP_DIR:-none}" >&2
    fi
    exit "$rc"
}
trap rollback_on_error EXIT INT TERM

find_local_repo() { # $1 = candidate directory, prints repository root
    _cand="$1"
    [ -n "$_cand" ] \
        && [ -f "$_cand/router/opt/etc/hrenvpn-xray/lib.sh" ] \
        && [ -f "$_cand/router/opt/etc/init.d/S99hrenvpn-xray" ] || return 1
    printf '%s' "$_cand"
}
# Resolve the repository root: local checkout, HX_REPO_SRC override, or
# download the main snapshot when the installer is piped via `curl ... | sh`.
resolve_source() {
    _find=""
    if [ -n "${HX_REPO_SRC:-}" ] && _find=$(find_local_repo "$HX_REPO_SRC"); then
        SRC="$_find"; return 0
    fi
    _selfdir=""
    if [ -n "${0:-}" ] && [ -f "$0" ]; then
        _selfdir=$(CDPATH= cd -- "$(dirname "$0")" 2>/dev/null && pwd) || _selfdir=""
    fi
    if [ -n "$_selfdir" ] && _find=$(find_local_repo "$_selfdir"); then
        SRC="$_find"; return 0
    fi
    if _find=$(find_local_repo "$(pwd)"); then
        SRC="$_find"; return 0
    fi

    _url="${HX_REPO_TARBALL:-https://github.com/Crasheer/HRENAVIGATOR/archive/refs/heads/main.tar.gz}"
    say "-- Downloading HRENAVIGATOR sources..."
    HX_TMP_SRC="/tmp/hrenvpn-install.$$"
    rm -rf "$HX_TMP_SRC" 2>/dev/null || true
    mkdir -p "$HX_TMP_SRC" || die "cannot create temp directory $HX_TMP_SRC"
    _tgz="$HX_TMP_SRC/repo.tar.gz"
    _got=0
    if command -v curl >/dev/null 2>&1; then
        curl -4 -fsSL --connect-timeout 15 --max-time 180 "$_url" -o "$_tgz" && _got=1
    fi
    if [ "$_got" != "1" ] && command -v wget >/dev/null 2>&1; then
        _w4=""
        wget --help 2>&1 | grep -q -- '-4' && _w4="-4"
        wget $_w4 -q -T 20 -O "$_tgz" "$_url" && _got=1
    fi
    [ "$_got" = "1" ] || die "cannot download $_url (install curl: opkg install curl ca-bundle)"
    tar -xzf "$_tgz" -C "$HX_TMP_SRC" >/dev/null 2>&1 || die "cannot extract repository archive"
    rm -f "$_tgz"
    _find=""
    for _d in "$HX_TMP_SRC"/HRENAVIGATOR-*; do
        [ -d "$_d" ] || continue
        _find=$(find_local_repo "$_d") && break
        _find=""
    done
    [ -n "$_find" ] || die "downloaded archive does not contain HRENAVIGATOR files"
    SRC="$_find"
}

install_packages() { # $1 = space-separated Entware package names, [$2 = install|upgrade]
    [ -n "${1:-}" ] || return 0
    command -v opkg >/dev/null 2>&1 || die "opkg not found: install Entware on the router first"
    _hx_action="${2:-install}"
    case "$_hx_action" in upgrade) ;; *) _hx_action="install" ;; esac
    if [ "$_hx_action" = "upgrade" ]; then
        say "-- Upgrading Entware packages:$1"
    else
        say "-- Installing Entware packages:$1"
    fi
    # Some Keenetic routers resolve AAAA records but have no working IPv6.
    # opkg invokes wget; put a temporary IPv4-only wget wrapper first in PATH.
    _hx_saved_path="$PATH"
    _hx_w4dir=""
    _hx_wget=$(command -v wget 2>/dev/null || true)
    if [ -n "$_hx_wget" ] && "$_hx_wget" --help 2>&1 | grep -q -- '-4'; then
        _hx_w4dir="/tmp/hrenvpn-opkg-ipv4.$$"
        if mkdir -p "$_hx_w4dir" 2>/dev/null; then
            printf '#!/bin/sh\nexec "%s" -4 "$@"\n' "$_hx_wget" > "$_hx_w4dir/wget" 2>/dev/null \
                && chmod 755 "$_hx_w4dir/wget" 2>/dev/null \
                && { PATH="$_hx_w4dir:$PATH"; export PATH; }
        fi
    fi
    opkg update >/dev/null 2>&1 || warn "opkg update reported errors, continuing"
    # shellcheck disable=SC2086
    if ! opkg "$_hx_action" $1; then
        [ -n "$_hx_w4dir" ] && rm -rf "$_hx_w4dir" 2>/dev/null
        PATH="$_hx_saved_path"; export PATH
        die "opkg $_hx_action failed:$1"
    fi
    [ -n "$_hx_w4dir" ] && rm -rf "$_hx_w4dir" 2>/dev/null
    PATH="$_hx_saved_path"; export PATH
}

php_cgi() { # run PHP-CGI without inherited lighttpd CGI request variables
    _pce="/opt/bin/env"
    [ -x "$_pce" ] || _pce="env"
    "$_pce" -i PATH="/opt/bin:/opt/sbin:/usr/bin:/bin:/usr/sbin:/sbin" "$PHP_CGI" "$@"
}

ensure_dependencies() {
    [ -d /opt/etc ] || die "Entware (/opt) not found: install Entware on the router first"
    _need=""
    [ -x "$LIGHTTPD" ] || _need="$_need lighttpd lighttpd-mod-cgi lighttpd-mod-setenv"
    [ -x "$JQ" ] || _need="$_need jq"
    [ -x "$CURL" ] || _need="$_need curl ca-bundle"
    [ -x "$PHP_CGI" ] || _need="$_need php8-cgi php8-mod-curl"
    install_packages "$_need"

    [ -x "$PHP_CGI" ] || die "PHP CGI not found: $PHP_CGI (opkg install php8-cgi php8-mod-curl php8-mod-sodium)"
    _mods=$(php_cgi -m 2>/dev/null)
    _need_php=""
    printf '%s\n' "$_mods" | grep -q '^curl$' || _need_php="$_need_php php8-mod-curl"
    printf '%s\n' "$_mods" | grep -q '^sodium$' || _need_php="$_need_php php8-mod-sodium"
    if [ -n "$_need_php" ]; then
        install_packages "$_need_php"
        _mods=$(php_cgi -m 2>/dev/null)
    fi
    printf '%s\n' "$_mods" | grep -q '^curl$' \
        || die "PHP curl extension missing (opkg install php8-mod-curl)"
    printf '%s\n' "$_mods" | grep -q '^sodium$' \
        || die "PHP sodium extension missing (opkg install php8-mod-sodium or libsodium/php8-mod-sodium)"

    # Entware curl can be newer than a pre-existing libcurl (for example curl
    # 8.23 with libcurl 8.15 -> undefined symbol curl_multi_get_offt). Upgrade
    # libcurl/nghttp2 and curl when curl fails to start.
    if [ -x "$CURL" ] && ! "$CURL" --version >/dev/null 2>&1; then
        say "-- Repairing curl/libcurl mismatch..."
        # Fresh routers may not have libnghttp2 at all (curl then fails with
        # "libnghttp2.so.14: cannot open shared object file"). Upgrade would
        # skip a missing package, so install it first.
        if ! opkg list-installed 2>/dev/null | grep -q '^libnghttp2 '; then
            install_packages "libnghttp2" install
        fi
        install_packages "libcurl libnghttp2" upgrade
        if ! "$CURL" --version >/dev/null 2>&1; then
            install_packages "curl ca-bundle" upgrade
        fi
        "$CURL" --version >/dev/null 2>&1 \
            || die "curl still fails to start; run 'opkg update && opkg upgrade libcurl' manually"
    fi
}

# XKeen's default 03_inbounds.json has only the redirect inbound on 1181;
# watchdog needs a local SOCKS inbound (127.0.0.1:1182). Add it once, with
# backup and config test; never touch 03_inbounds.json if such inbound exists.
ensure_health_socks_inbound() {
    _inb="$XRAY_CFG/03_inbounds.json"
    if [ ! -f "$_inb" ]; then
        warn "03_inbounds.json not found: watchdog will report local SOCKS unavailable"
        return 0
    fi
    if jq -e --argjson p "$HEALTH_SOCKS_PORT" \
        'any(.inbounds[]?; (.protocol // "") == "socks" and (.port // 0) == $p)' \
        "$_inb" >/dev/null 2>&1; then
        return 0
    fi
    if netstat -tuln 2>/dev/null | grep -q ":$HEALTH_SOCKS_PORT "; then
        warn "port $HEALTH_SOCKS_PORT is already in use; health-check SOCKS inbound was not added"
        return 0
    fi
    _bak="$DEST/backups/03_inbounds.pre-health-socks.json"
    if [ ! -f "$_bak" ]; then
        cp -p "$_inb" "$_bak" 2>/dev/null || { warn "cannot back up 03_inbounds.json; health-check SOCKS inbound was not added"; return 0; }
        chmod 600 "$_bak" 2>/dev/null || true
    fi
    _tmp="$XRAY_CFG/.03_inbounds.hrenvpn.$$"
    if ! jq --argjson p "$HEALTH_SOCKS_PORT" '
        .inbounds = ((.inbounds // []) + [{
          "tag": "socks-in",
          "listen": "127.0.0.1",
          "port": $p,
          "protocol": "socks",
          "settings": {"auth": "noauth", "udp": true},
          "sniffing": {"enabled": true, "destOverride": ["http", "tls"]}
        }])' "$_inb" > "$_tmp" 2>/dev/null; then
        rm -f "$_tmp" 2>/dev/null || true
        warn "cannot update 03_inbounds.json; health-check SOCKS inbound was not added"
        return 0
    fi
    if ! chmod 644 "$_tmp" 2>/dev/null || ! mv -f "$_tmp" "$_inb" 2>/dev/null; then
        rm -f "$_tmp" 2>/dev/null || true
        warn "cannot replace 03_inbounds.json; health-check SOCKS inbound was not added"
        return 0
    fi
    if ! "$XRAY_BIN" run -test -confdir "$XRAY_CFG" >/dev/null 2>&1; then
        cp -p "$_bak" "$_inb" 2>/dev/null || true
        warn "Xray config test failed after adding SOCKS inbound; 03_inbounds.json restored"
        return 0
    fi
    say "-- Added local SOCKS inbound 127.0.0.1:$HEALTH_SOCKS_PORT for watchdog"
    say "-- Backup: $_bak"
    if [ -x "$XKEEN_INIT" ]; then
        "$XKEEN_INIT" restart >/dev/null 2>&1 || warn "cannot restart XKeen; restart it manually to activate the SOCKS inbound"
    fi
}

# Enable Xray StatsService metrics on loopback for the live traffic graph.
# The config is merged with 06_policy.json by Xray's confdir loader; outgoing
# VLESS counters make the graph show real tunnel speed in XKeen Redirect mode.
ensure_xray_metrics() {
    _src="$PKG/xray-metrics.json"
    _dst="$XRAY_CFG/08_hx_metrics.json"
    [ -f "$_src" ] || { warn "xray-metrics.json not found in package"; return 0; }
    if [ -f "$_dst" ] && [ "$(cat "$_src" 2>/dev/null)" = "$(cat "$_dst" 2>/dev/null)" ]; then
        return 0
    fi
    if [ ! -f "$_dst" ] && netstat -tuln 2>/dev/null | grep -q ":10086 "; then
        warn "port 10086 is already in use; Xray metrics was not enabled (traffic graph will use WAN counters)"
        return 0
    fi
    _bak="$DEST/backups/08_hx_metrics.pre-install.json"
    if [ -f "$_dst" ] && [ ! -f "$_bak" ]; then
        cp -p "$_dst" "$_bak" 2>/dev/null || true
        chmod 600 "$_bak" 2>/dev/null || true
    fi
    _old="$XRAY_CFG/.08_hx_metrics.old.$$"
    rm -f "$_old" 2>/dev/null || true
    if [ -f "$_dst" ]; then
        cp -p "$_dst" "$_old" 2>/dev/null || true
    fi
    _tmp="$XRAY_CFG/.08_hx_metrics.new.$$"
    if ! cp "$_src" "$_tmp" 2>/dev/null || ! chmod 644 "$_tmp" 2>/dev/null || ! mv -f "$_tmp" "$_dst" 2>/dev/null; then
        rm -f "$_tmp" "$_old" 2>/dev/null || true
        warn "cannot install 08_hx_metrics.json; traffic graph will use WAN counters"
        return 0
    fi
    if ! "$XRAY_BIN" run -test -confdir "$XRAY_CFG" >/dev/null 2>&1; then
        if [ -f "$_old" ]; then
            mv -f "$_old" "$_dst" 2>/dev/null || true
        else
            rm -f "$_dst" 2>/dev/null || true
        fi
        rm -f "$_old" 2>/dev/null || true
        warn "Xray config test failed after enabling metrics; 08_hx_metrics.json restored"
        return 0
    fi
    rm -f "$_old" 2>/dev/null || true
    say "-- Enabled Xray metrics on 127.0.0.1:10086 for the live traffic graph"
    if [ -x "$XKEEN_INIT" ]; then
        "$XKEEN_INIT" restart >/dev/null 2>&1 || warn "cannot restart XKeen; restart it manually to activate Xray metrics"
    fi
}

# Cache the Xray core version. The traffic graph needs Xray >= 26.12.22 for
# live outbound downlink counters; older cores fall back to WAN counters.
cache_xray_version() {
    _xf="$DEST/xray-version"
    _ver=""
    if [ -f /opt/etc/xray/light-bundle ]; then
        _ver=$(awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^v[0-9]+\.[0-9]+\.[0-9]+/) { sub(/^v/, "", $i); print $i; exit } }' /opt/etc/xray/light-bundle 2>/dev/null)
    fi
    if [ -z "$_ver" ] && [ -x "$XRAY_BIN" ]; then
        _ver=$("$XRAY_BIN" version 2>/dev/null | head -n 1 | awk '{ print $2; exit }')
    fi
    _ver=$(printf '%s' "$_ver" | tr -d ' \r\n')
    case "$_ver" in
        [0-9]*.[0-9]*.[0-9]*) ;;
        *) _ver="" ;;
    esac
    if [ -z "$_ver" ]; then
        rm -f "$_xf" 2>/dev/null || true
        warn "cannot detect Xray version; traffic graph will use WAN counters"
        return 0
    fi
    if printf '%s\n' "$_ver" > "$_xf.tmp" 2>/dev/null && chmod 644 "$_xf.tmp" 2>/dev/null && mv -f "$_xf.tmp" "$_xf" 2>/dev/null; then
        say "-- Xray core version: $_ver"
    else
        rm -f "$_xf.tmp" 2>/dev/null || true
        warn "cannot save Xray version"
    fi
}

validate_ipv4() {
    _vip="$1"
    case "$_vip" in
        ''|0.0.0.0|.*|*.|*..*|*[!0-9.]*) return 1 ;;
    esac
    _vip_old_ifs=$IFS
    IFS=.
    set -- $_vip
    IFS=$_vip_old_ifs
    [ "$#" -eq 4 ] || return 1
    for _vip_oct in "$@"; do
        case "$_vip_oct" in
            ''|*[!0-9]*) return 1 ;;
        esac
        [ "${#_vip_oct}" -le 3 ] && [ "$_vip_oct" -le 255 ] || return 1
    done
    return 0
}

[ "$(id -u 2>/dev/null)" = "0" ] || die "run this script as root (SSH into the router as root)"

resolve_source
PKG="$SRC/router/opt/etc/hrenvpn-xray"
INIT_SRC="$SRC/router/opt/etc/init.d/S99hrenvpn-xray"
VER_SRC="$SRC/VERSION"

for f in lib.sh ops.sh auto-select.sh watchdog.sh ip-sync.sh sub-refresh.sh auto-apply.sh update.sh update-xray.sh keendns-sync.sh proxy0-setup.sh traffic-sampler.sh \
         ndm_auth.php vless_parse.awk panel.conf lighttpd.conf.in xray-metrics.json; do
    [ -f "$PKG/$f" ] || die "missing package file: router/opt/etc/hrenvpn-xray/$f"
done
[ -f "$PKG/cgi-bin/api.sh" ] || die "missing package file: cgi-bin/api.sh"
for f in index.html app.js style.css; do
    [ -f "$PKG/www/$f" ] || die "missing package file: www/$f"
done
[ -f "$INIT_SRC" ] || die "missing package file: router/opt/etc/init.d/S99hrenvpn-xray"
[ -f "$VER_SRC" ] || die "missing package file: VERSION"

# XKeen + Xray must already be installed (step 1 in README).
[ -d "$XRAY_CFG" ] && [ -f "$XRAY_CFG/04_outbounds.json" ] \
    || die "XKeen/Xray not found: $XRAY_CFG/04_outbounds.json (install XKeen first, see README)"
[ -x "$XRAY_BIN" ] || die "Xray binary not found: $XRAY_BIN (install XKeen first, see README)"
# XKeen init script differs between versions: modern XKeen uses S24xray,
# older versions and the light bundle use S99xkeen.
if [ -f "/opt/etc/xray/light-bundle" ] && [ -x "/opt/etc/init.d/S99xkeen" ]; then
    XKEEN_INIT="/opt/etc/init.d/S99xkeen"
elif [ -x "/opt/etc/init.d/S24xray" ]; then
    XKEEN_INIT="/opt/etc/init.d/S24xray"
elif [ -x "/opt/etc/init.d/S99xkeen" ]; then
    XKEEN_INIT="/opt/etc/init.d/S99xkeen"
fi
[ -n "$XKEEN_INIT" ] || die "XKeen init script not found: /opt/etc/init.d/S24xray or /opt/etc/init.d/S99xkeen (install XKeen first, see README)"

ensure_dependencies

say "== HRENAVIGATOR install =="
say "Source:  $SRC"
say "Target:  $DEST"

mkdir -p "$DEST/www" "$DEST/cgi-bin" "$DEST/backups" "$LOGDIR" || die "cannot create target directories"
chmod 700 "$DEST/backups" "$LOGDIR" 2>/dev/null || true

# Keep existing panel settings on upgrade; create panel.conf only on first install.
if [ ! -f "$DEST/panel.conf" ]; then
    cp "$PKG/panel.conf" "$DEST/panel.conf" || die "cannot create panel.conf"
    chmod 644 "$DEST/panel.conf"
fi
# shellcheck disable=SC1090
. "$DEST/panel.conf" || die "cannot read $DEST/panel.conf"

validate_ipv4 "${HX_LISTEN_IP:-}" \
    || die "HX_LISTEN_IP in panel.conf must be a valid IPv4 address (not 0.0.0.0)"
case "${HX_LISTEN_PORT:-}" in
    ''|*[!0-9]*) die "HX_LISTEN_PORT in panel.conf must be a number" ;;
esac
[ "$HX_LISTEN_PORT" -ge 1 ] && [ "$HX_LISTEN_PORT" -le 65535 ] \
    || die "HX_LISTEN_PORT in panel.conf must be between 1 and 65535"

# Back up managed files (never state.json or user data).
STAMP=$(date '+%Y%m%d-%H%M%S')
BACKUP_DIR="$DEST/backups/install-$STAMP"
[ -d "$BACKUP_DIR" ] && BACKUP_DIR="$BACKUP_DIR-$$"
mkdir -p "$BACKUP_DIR" || die "cannot create backup directory"
chmod 700 "$BACKUP_DIR"
for f in lib.sh ops.sh auto-select.sh watchdog.sh ip-sync.sh sub-refresh.sh auto-apply.sh update.sh update-xray.sh keendns-sync.sh proxy0-setup.sh traffic-sampler.sh VERSION \
         ndm_auth.php vless_parse.awk panel.conf lighttpd.conf.in lighttpd.conf; do
    [ -f "$DEST/$f" ] && cp -p "$DEST/$f" "$BACKUP_DIR/$f" 2>/dev/null || true
done
[ -f "$DEST/cgi-bin/api.sh" ] && cp -p "$DEST/cgi-bin/api.sh" "$BACKUP_DIR/api.sh" 2>/dev/null || true
for f in index.html app.js style.css; do
    [ -f "$DEST/www/$f" ] && cp -p "$DEST/www/$f" "$BACKUP_DIR/www-$f" 2>/dev/null || true
done
[ -f "$INIT_DST" ] && cp -p "$INIT_DST" "$BACKUP_DIR/S99hrenvpn-xray" 2>/dev/null || true
[ -f "$CRON_FILE" ] && cp -p "$CRON_FILE" "$BACKUP_DIR/crontab-root.before" 2>/dev/null || true
[ -f "$DEST/backups/04_outbounds.pre-install.json" ] && cp -p "$DEST/backups/04_outbounds.pre-install.json" "$BACKUP_DIR/04_outbounds.pre-install.json" 2>/dev/null || true
[ -f "$XRAY_CFG/03_inbounds.json" ] && cp -p "$XRAY_CFG/03_inbounds.json" "$BACKUP_DIR/03_inbounds.json" 2>/dev/null || true
[ -f "$XRAY_CFG/08_hx_metrics.json" ] && cp -p "$XRAY_CFG/08_hx_metrics.json" "$BACKUP_DIR/08_hx_metrics.json" 2>/dev/null || true
HX_BACKUP_READY=1
say "-- Backup: $BACKUP_DIR"

install_file() { # $1 source, $2 target, $3 mode
    cp "$1" "$2.new" || die "cannot copy $2"
    chmod "$3" "$2.new" || die "cannot chmod $2"
    mv -f "$2.new" "$2" || die "cannot replace $2"
    chown root:root "$2" 2>/dev/null || true
}

# Services and helpers. state.json and backups are never overwritten.
for f in lib.sh ops.sh auto-select.sh watchdog.sh ip-sync.sh sub-refresh.sh auto-apply.sh update.sh update-xray.sh keendns-sync.sh proxy0-setup.sh traffic-sampler.sh; do
    install_file "$PKG/$f" "$DEST/$f" 755
done
install_file "$VER_SRC" "$DEST/VERSION" 644

# NDMS auth endpoint follows the LAN IP from panel.conf (default is 192.168.1.1).
sed "s|^HX_NDM_AUTH_URL=.*|HX_NDM_AUTH_URL=\"http://$HX_LISTEN_IP/auth\"|" \
    "$DEST/lib.sh" > "$DEST/lib.sh.tmp" || die "cannot configure NDMS auth URL"
chmod 755 "$DEST/lib.sh.tmp"
mv -f "$DEST/lib.sh.tmp" "$DEST/lib.sh" || die "cannot replace lib.sh"

for f in ndm_auth.php vless_parse.awk lighttpd.conf.in; do
    install_file "$PKG/$f" "$DEST/$f" 644
done
for f in "$PKG"/www/*; do
    [ -f "$f" ] || continue
    install_file "$f" "$DEST/www/$(basename "$f")" 644
done
install_file "$PKG/cgi-bin/api.sh" "$DEST/cgi-bin/api.sh" 755
install_file "$INIT_SRC" "$INIT_DST" 755

sed -e "s|@HX_LISTEN_IP@|$HX_LISTEN_IP|g" -e "s|@HX_LISTEN_PORT@|$HX_LISTEN_PORT|g" \
    "$DEST/lighttpd.conf.in" > "$DEST/lighttpd.conf.new" || die "cannot generate lighttpd.conf"
chmod 644 "$DEST/lighttpd.conf.new"
mv -f "$DEST/lighttpd.conf.new" "$DEST/lighttpd.conf" || die "cannot install lighttpd.conf"

# Initial state for a fresh install only.
if [ ! -s "$DEST/state.json" ]; then
    printf '%s\n' '{"version":1,"next_id":1,"active_server":"","subscriptions":[],"updated":0}' > "$DEST/state.json.tmp" \
        || die "cannot create state.json"
    chmod 600 "$DEST/state.json.tmp"
    mv -f "$DEST/state.json.tmp" "$DEST/state.json" || die "cannot install state.json"
fi
chmod 600 "$DEST/state.json"

# Keep a one-time copy of the stock Xray outbounds for rollback.
if [ ! -f "$DEST/backups/04_outbounds.pre-install.json" ]; then
    cp -p "$XRAY_CFG/04_outbounds.json" "$DEST/backups/04_outbounds.pre-install.json" \
        || die "cannot back up stock outbounds"
    chmod 600 "$DEST/backups/04_outbounds.pre-install.json"
fi

# Watchdog health check needs local SOCKS; add it once if the XKeen config lacks it.
ensure_health_socks_inbound
# Live traffic graph uses Xray outbound counters (metrics on loopback).
ensure_xray_metrics
# Cache Xray version for live-metrics capability (>= 26.12.22) vs WAN fallback.
cache_xray_version

# Drop legacy local credentials from older panel versions.
if [ -f "$DEST/auth.conf" ] || [ -f "$DEST/initial-password.txt" ]; then
    rm -f "$DEST/auth.conf" "$DEST/initial-password.txt"
    rm -f /tmp/hrenvpn-xray/sessions/* 2>/dev/null || true
    rm -f /tmp/hrenvpn-xray/login.* 2>/dev/null || true
    say "-- Removed legacy local auth files"
fi

# Cron entries (idempotent; other crontab lines are preserved).
mkdir -p "$CRON_DIR" || die "cannot create cron directory"
[ -f "$CRON_FILE" ] || : > "$CRON_FILE" || die "cannot create root crontab"
chmod 600 "$CRON_FILE"

add_cron() { # $1 schedule, $2 command
    cmd="$2"
    if ! grep -v '^[[:space:]]*#' "$CRON_FILE" 2>/dev/null | grep -Fq "$cmd"; then
        if [ -s "$CRON_FILE" ] && [ -n "$(tail -c 1 "$CRON_FILE" 2>/dev/null)" ]; then
            printf '\n' >> "$CRON_FILE"
        fi
        printf '%s %s >/dev/null 2>&1\n' "$1" "$cmd" >> "$CRON_FILE" || die "cannot update root crontab"
        say "-- Cron added: $1 $cmd"
    fi
}
add_cron "*/2 * * * *" "/opt/etc/hrenvpn-xray/ip-sync.sh"
add_cron "* * * * *" "/opt/etc/hrenvpn-xray/auto-select.sh"
add_cron "* * * * *" "/opt/etc/hrenvpn-xray/watchdog.sh"
add_cron "* * * * *" "/opt/etc/hrenvpn-xray/sub-refresh.sh"
add_cron "* * * * *" "/opt/etc/hrenvpn-xray/auto-apply.sh"
add_cron "* * * * *" "/opt/etc/hrenvpn-xray/keendns-sync.sh"
add_cron "* * * * *" "/opt/etc/hrenvpn-xray/proxy0-setup.sh"
add_cron "* * * * *" "/opt/etc/init.d/S99hrenvpn-xray start"
add_cron "*/10 * * * *" "/opt/etc/hrenvpn-xray/update.sh auto"
chmod 600 "$CRON_FILE"
# BusyBox crond rescans its spool directory only when the directory mtime changes.
# Appending new lines to the existing "root" file does not change it, so nudge
# crond to pick up new jobs (for example auto-apply.sh) within a minute.
touch "$CRON_DIR" 2>/dev/null || true

say "-- Syntax checks"
"$LIGHTTPD" -tt -f "$DEST/lighttpd.conf" >/dev/null 2>&1 || die "lighttpd.conf failed validation"
for f in lib.sh ops.sh auto-select.sh watchdog.sh ip-sync.sh sub-refresh.sh auto-apply.sh update.sh update-xray.sh keendns-sync.sh proxy0-setup.sh traffic-sampler.sh; do
    sh -n "$DEST/$f" || die "syntax error in $f"
done
sh -n "$DEST/cgi-bin/api.sh" || die "syntax error in api.sh"
sh -n "$INIT_DST" || die "syntax error in init script"
php_cgi -l "$DEST/ndm_auth.php" >/dev/null 2>&1 || die "syntax error in ndm_auth.php"

# (Re)start only the dedicated panel instance; other lighttpd instances are untouched.
mkdir -p "$RUN_DIR" "$LOGDIR"
chmod 700 "$RUN_DIR"
if "$INIT_DST" status >/dev/null 2>&1; then
    "$INIT_DST" restart || die "cannot restart the panel"
else
    "$INIT_DST" start || die "cannot start the panel"
fi
"$INIT_DST" status || die "panel is not running"

# Fix KeenDNS proxies that point to loopback instead of the panel's LAN address.
"$DEST/keendns-sync.sh" >/dev/null 2>&1 || true

# Ensure native Keenetic Proxy0 (Xray -> 127.0.0.1:1182) is configured.
# If the NDMS "proxy" component is missing, it is queued and installed with a
# single reboot; the cron job finishes Proxy0 setup after the reboot.
"$DEST/proxy0-setup.sh" >/dev/null 2>&1 || true

say ""
say "== Done =="
say "Panel URL:   http://$HX_LISTEN_IP:$HX_LISTEN_PORT/"
say "Login:       Keenetic web UI credentials (NDMS), LAN access only"
say "Logs:        $LOGDIR/panel.log, $LOGDIR/lighttpd-error.log, /opt/var/log/xray/error.log"
say "Backups:     $DEST/backups/"
say "Cron:        ip-sync (2 min), panel-autostart + traffic sampler, auto-select, watchdog, sub-refresh, auto-apply, keendns-sync, proxy0-setup (every minute), self-update (every 10 min)"
say "Settings:    $DEST/panel.conf"
