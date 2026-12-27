#!/bin/sh
# HRENAVIGATOR lightweight Xray/XKeen-compatible runtime for Keenetic routers (mipsel and aarch64).
# Intended for routers with limited internal storage:
#   - Xray-core v26.12.22, UPX-packed: ~9.3 MB (mipsel) / ~10 MB (aarch64);
#   - XKeen-compatible init script (Redirect mode, port 1181 + local SOCKS 1182);
#   - clean default configs, no GeoIP/GeoSite.
# All files come from this repository. Root required.
#
# One-liner (SSH as root):
#   curl -fsSL https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install-xray.sh | sh
# Or from a local checkout: sh install-xray.sh
set -u
export PATH="/opt/bin:/opt/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

DEST_XRAY="/opt/sbin/xray"
DEST_INIT="/opt/etc/init.d/S99xkeen"
DEST_CFG="/opt/etc/xray/configs"
DEST_XKEEN="/opt/etc/xkeen"
DEST_DAT="/opt/etc/xray/dat"
DEST_LOG="/opt/var/log/xray"
MARKER="/opt/etc/xray/light-bundle"

say() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

TMP_SRC=""
cleanup() {
    if [ -n "$TMP_SRC" ] && [ -d "$TMP_SRC" ]; then
        rm -rf "$TMP_SRC" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

[ "$(id -u 2>/dev/null)" = "0" ] || die "run this script as root (SSH into the router as root)"
[ -d /opt/etc ] || die "Entware (/opt) not found"

# Select the bundle for this router architecture.
_arch=$(uname -m 2>/dev/null || echo "")
case "$_arch" in
    mips|mipsel|mipsle|mips32le)
        BUNDLE="light"
        ARCH_LABEL="mipsel"
        OPKG_ARCH="mipsel"
        MIN_FREE_KB=11000
        ;;
    aarch64|arm64|arm64-v8a)
        BUNDLE="light-arm64"
        ARCH_LABEL="aarch64"
        OPKG_ARCH="aarch64"
        MIN_FREE_KB=13000
        ;;
    *)
        die "light Xray bundle is for mipsel and aarch64 only (detected: ${_arch:-unknown}); use standard XKeen for this router"
        ;;
esac
_opkg_arch=$(opkg print-architecture 2>/dev/null | awk '{print $2}' | tr '\n' ' ')
case "$_opkg_arch" in
    *"$OPKG_ARCH"*) ;;
    *) die "light Xray bundle is for ${ARCH_LABEL} Entware only (detected: ${_opkg_arch:-unknown}); use standard XKeen for this router" ;;
esac

find_repo() { # $1 = candidate repository root
    _cand="$1"
    [ -n "$_cand" ] \
        && [ -f "$_cand/$BUNDLE/opt/sbin/xray" ] \
        && [ -f "$_cand/$BUNDLE/opt/etc/init.d/S99xkeen" ] \
        && [ -f "$_cand/$BUNDLE/opt/etc/xray/configs/04_outbounds.json" ] || return 1
    printf '%s' "$_cand"
}

SRC=""
if [ -n "${HX_REPO_SRC:-}" ] && _f=$(find_repo "$HX_REPO_SRC"); then
    SRC="$_f"
fi
if [ -z "$SRC" ]; then
    _sd=""
    if [ -n "${0:-}" ] && [ -f "$0" ]; then
        _sd=$(CDPATH= cd -- "$(dirname "$0")" 2>/dev/null && pwd) || _sd=""
    fi
    if [ -n "$_sd" ] && _f=$(find_repo "$_sd"); then SRC="$_f"; fi
fi
if [ -z "$SRC" ] && _f=$(find_repo "$(pwd)"); then SRC="$_f"; fi

if [ -z "$SRC" ]; then
    # curl ... | sh: download the repository snapshot into RAM (/tmp).
    _url="${HX_REPO_TARBALL:-https://github.com/Crasheer/HRENAVIGATOR/archive/refs/heads/main.tar.gz}"
    say "-- Downloading HRENAVIGATOR light Xray bundle (${ARCH_LABEL})..."
    TMP_SRC="/tmp/hrenvpn-xray-light.$$"
    rm -rf "$TMP_SRC" 2>/dev/null || true
    mkdir -p "$TMP_SRC" || die "cannot create temp directory $TMP_SRC"
    _tgz="$TMP_SRC/repo.tar.gz"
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
    tar -xzf "$_tgz" -C "$TMP_SRC" >/dev/null 2>&1 || die "cannot extract repository archive"
    rm -f "$_tgz"
    for _d in "$TMP_SRC"/HRENAVIGATOR-*; do
        [ -d "$_d" ] || continue
        _f=$(find_repo "$_d") && SRC="$_f" && break
    done
    [ -n "$SRC" ] || die "downloaded archive does not contain the ${ARCH_LABEL} light Xray bundle"
fi

LIGHT="$SRC/$BUNDLE"

for _need in \
    "$LIGHT/opt/sbin/xray" \
    "$LIGHT/opt/etc/init.d/S99xkeen" \
    "$LIGHT/opt/etc/xray/configs/01_log.json" \
    "$LIGHT/opt/etc/xray/configs/02_dns.json" \
    "$LIGHT/opt/etc/xray/configs/03_inbounds.json" \
    "$LIGHT/opt/etc/xray/configs/04_outbounds.json" \
    "$LIGHT/opt/etc/xray/configs/05_routing.json" \
    "$LIGHT/opt/etc/xray/configs/06_policy.json" \
    "$LIGHT/opt/etc/xkeen/ip_exclude.lst" \
    "$LIGHT/opt/etc/xkeen/port_exclude.lst" \
    "$LIGHT/opt/etc/xkeen/port_proxying.lst"; do
    [ -f "$_need" ] || die "missing bundle file: ${_need#$SRC/}"
done

avail=$(df -Pk /opt 2>/dev/null | awk 'NR==2 {print $4}')
case "$avail" in ''|*[!0-9]*) avail=0 ;; esac
[ "$avail" -ge "$MIN_FREE_KB" ] \
    || die "not enough space in /opt: ${avail} KiB free, need at least ${MIN_FREE_KB} KiB"

if [ -e "$DEST_XRAY" ] || [ -e "$DEST_INIT" ] || [ -e "$DEST_CFG/04_outbounds.json" ]; then
    if [ -f "$MARKER" ] || [ "${HX_LIGHT_FORCE:-0}" = "1" ]; then
        say "-- Existing Xray/XKeen files found: updating light bundle (configs preserved)"
        if [ -x "$DEST_INIT" ] && pidof xray >/dev/null 2>&1; then
            "$DEST_INIT" stop >/dev/null 2>&1 || true
        fi
    else
        die "XKeen/Xray already exists (found $DEST_XRAY or $DEST_INIT or $DEST_CFG/04_outbounds.json); use its own installer/updater or set HX_LIGHT_FORCE=1"
    fi
fi

mkdir -p "$DEST_CFG" "$DEST_XKEEN" "$DEST_DAT" "$DEST_LOG" /opt/etc/init.d /opt/sbin \
    || die "cannot create target directories"

install_file() { # $1 source, $2 target, $3 mode
    cp "$1" "$2.new" || die "cannot copy $2"
    chmod "$3" "$2.new" || die "cannot chmod $2"
    mv -f "$2.new" "$2" || die "cannot replace $2"
    chown root:root "$2" 2>/dev/null || true
}
install_if_missing() { # $1 source, $2 target, $3 mode
    [ -f "$2" ] || install_file "$1" "$2" "$3"
}

say "-- Installing Xray (UPX-packed, ${ARCH_LABEL})..."
install_file "$LIGHT/opt/sbin/xray" "$DEST_XRAY" 755

say "-- Installing XKeen-compatible init and default configs..."
install_file "$LIGHT/opt/etc/init.d/S99xkeen" "$DEST_INIT" 755
for _cfg in 01_log.json 02_dns.json 03_inbounds.json 04_outbounds.json 05_routing.json 06_policy.json; do
    install_if_missing "$LIGHT/opt/etc/xray/configs/$_cfg" "$DEST_CFG/$_cfg" 644
done
for _lst in ip_exclude.lst port_exclude.lst port_proxying.lst; do
    install_if_missing "$LIGHT/opt/etc/xkeen/$_lst" "$DEST_XKEEN/$_lst" 644
done
if [ -f "$LIGHT/xray/LICENSE" ]; then
    install_if_missing "$LIGHT/xray/LICENSE" "/opt/etc/xray/LICENSE" 644
fi
printf '%s\n' "HRENAVIGATOR light Xray bundle: Xray-core v26.12.22 linux/${ARCH_LABEL} (UPX 5.3.1)" > "$MARKER.tmp" \
    && chmod 644 "$MARKER.tmp" && mv -f "$MARKER.tmp" "$MARKER"

sh -n "$DEST_INIT" || die "syntax error in S99xkeen"
say "-- Checking Xray binary (UPX unpack test)..."
"$DEST_XRAY" version >/dev/null 2>&1 || die "xray binary failed to start; check device arch/RAM"
say "-- Testing Xray config..."
"$DEST_XRAY" run -test -confdir "$DEST_CFG" >/dev/null 2>&1 \
    || die "xray config test failed: $DEST_CFG"

say "-- Starting XKeen-compatible service..."
if pidof xray >/dev/null 2>&1; then
    "$DEST_INIT" restart || die "S99xkeen restart failed"
else
    "$DEST_INIT" start || die "S99xkeen start failed"
fi
_i=0
while [ "$_i" -lt 20 ]; do
    pidof xray >/dev/null 2>&1 && break
    sleep 1 2>/dev/null || true
    _i=$((_i + 1))
done
pidof xray >/dev/null 2>&1 || die "Xray did not start; see /opt/var/log/xray/error.log and S99xkeen output"

say ""
say "== Done =="
say "Xray:     $DEST_XRAY (Xray-core v26.12.22 ${ARCH_LABEL}, UPX; $(du -k "$DEST_XRAY" 2>/dev/null | awk '{printf "%.1f", $1/1024}') MB on flash)"
say "Service:  $DEST_INIT (XKeen-compatible, Redirect; ports 1181 and 127.0.0.1:1182)"
say "Configs:  $DEST_CFG"
say "Free:     $(df -Pk /opt 2>/dev/null | awk 'NR==2 {print $4 " KiB"}') in /opt"
say "Next:     curl -4 -fsSL https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install.sh | sh"
