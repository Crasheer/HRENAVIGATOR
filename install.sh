#!/bin/sh
# HRENAVIGATOR installer for Keenetic routers with Entware and XKeen.
# Run as root from the repository root: sh install.sh
set -u

SRC=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
PKG="$SRC/router/opt/etc/hrenvpn-xray"
INIT_SRC="$SRC/router/opt/etc/init.d/S99hrenvpn-xray"

DEST="/opt/etc/hrenvpn-xray"
INIT_DST="/opt/etc/init.d/S99hrenvpn-xray"
LOGDIR="/opt/var/log/hrenvpn-xray"
RUN_DIR="/tmp/hrenvpn-xray"
XRAY_CFG="/opt/etc/xray/configs"
XRAY_BIN="/opt/sbin/xray"
XKEEN_INIT="/opt/etc/init.d/S99xkeen"
LIGHTTPD="/opt/sbin/lighttpd"
PHP_CGI="/opt/bin/php8-cgi"
JQ="/opt/bin/jq"
CURL="/opt/bin/curl"
CRON_DIR="/opt/var/spool/cron/crontabs"
CRON_FILE="$CRON_DIR/root"

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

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

backup_ready=0
rollback_on_error() {
    rc=$?
    if [ "$rc" != "0" ] && [ "$backup_ready" = "1" ]; then
        printf 'Install failed. Code backup (if any): %s\n' "${BACKUP_DIR:-none}" >&2
    fi
    exit "$rc"
}
trap rollback_on_error EXIT

[ "$(id -u 2>/dev/null)" = "0" ] || die "run this script as root"

for f in lib.sh ops.sh auto-select.sh watchdog.sh ip-sync.sh sub-refresh.sh \
         ndm_auth.php vless_parse.awk panel.conf lighttpd.conf.in; do
    [ -f "$PKG/$f" ] || die "missing package file: router/opt/etc/hrenvpn-xray/$f"
done
[ -f "$PKG/cgi-bin/api.sh" ] || die "missing package file: cgi-bin/api.sh"
for f in index.html app.js style.css; do
    [ -f "$PKG/www/$f" ] || die "missing package file: www/$f"
done
[ -f "$INIT_SRC" ] || die "missing package file: router/opt/etc/init.d/S99hrenvpn-xray"

[ -d "$XRAY_CFG" ] && [ -f "$XRAY_CFG/04_outbounds.json" ] \
    || die "Xray config not found: $XRAY_CFG/04_outbounds.json (install XKeen/Xray first)"
[ -x "$XRAY_BIN" ] || die "Xray binary not found: $XRAY_BIN (install XKeen/Xray first)"
[ -x "$XKEEN_INIT" ] || die "XKeen init script not found: $XKEEN_INIT"
[ -x "$LIGHTTPD" ] || die "lighttpd not found: $LIGHTTPD (opkg install lighttpd lighttpd-mod-cgi lighttpd-mod-setenv)"
[ -x "$JQ" ] || die "jq not found: $JQ (opkg install jq)"
[ -x "$CURL" ] || die "curl not found: $CURL (opkg install curl ca-bundle)"
[ -x "$PHP_CGI" ] || die "PHP CGI not found: $PHP_CGI (opkg install php8-cgi php8-mod-curl)"
php_mods=$("$PHP_CGI" -m 2>/dev/null)
printf '%s\n' "$php_mods" | grep -q '^curl$' \
    || die "PHP curl extension missing (opkg install php8-mod-curl)"
printf '%s\n' "$php_mods" | grep -q '^sodium$' \
    || die "PHP sodium extension missing (opkg install php8-mod-sodium or libsodium/php8-mod-sodium)"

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
for f in lib.sh ops.sh auto-select.sh watchdog.sh ip-sync.sh sub-refresh.sh \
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
backup_ready=1
say "-- Backup: $BACKUP_DIR"

install_file() { # $1 source, $2 target, $3 mode
    cp "$1" "$2.new" || die "cannot copy $2"
    chmod "$3" "$2.new" || die "cannot chmod $2"
    mv -f "$2.new" "$2" || die "cannot replace $2"
    chown root:root "$2" 2>/dev/null || true
}

# Services and helpers. state.json and backups are never overwritten.
for f in lib.sh ops.sh auto-select.sh watchdog.sh ip-sync.sh sub-refresh.sh; do
    install_file "$PKG/$f" "$DEST/$f" 755
done

# NDMS auth endpoint follows the LAN IP from panel.conf (default is 192.168.3.1).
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
chmod 600 "$CRON_FILE"

say "-- Syntax checks"
"$LIGHTTPD" -tt -f "$DEST/lighttpd.conf" >/dev/null 2>&1 || die "lighttpd.conf failed validation"
for f in lib.sh ops.sh auto-select.sh watchdog.sh ip-sync.sh sub-refresh.sh; do
    sh -n "$DEST/$f" || die "syntax error in $f"
done
sh -n "$DEST/cgi-bin/api.sh" || die "syntax error in api.sh"
sh -n "$INIT_DST" || die "syntax error in init script"
"$PHP_CGI" -l "$DEST/ndm_auth.php" >/dev/null 2>&1 || die "syntax error in ndm_auth.php"

# (Re)start only the dedicated panel instance; other lighttpd instances are untouched.
mkdir -p "$RUN_DIR" "$LOGDIR"
chmod 700 "$RUN_DIR"
if "$INIT_DST" status >/dev/null 2>&1; then
    "$INIT_DST" restart || die "cannot restart the panel"
else
    "$INIT_DST" start || die "cannot start the panel"
fi
"$INIT_DST" status || die "panel is not running"

say ""
say "== Done =="
say "Panel URL:   http://$HX_LISTEN_IP:$HX_LISTEN_PORT/"
say "Login:       Keenetic web UI credentials (NDMS), LAN access only"
say "Logs:        $LOGDIR/panel.log, $LOGDIR/lighttpd-error.log, /opt/var/log/xray/error.log"
say "Backups:     $DEST/backups/"
say "Cron:        ip-sync (2 min), auto-select, watchdog, sub-refresh (every minute)"
say "Settings:    $DEST/panel.conf"
