#!/bin/sh
# hrenvpn-xray: reapply the active server when its subscription descriptor changed.
# Run from cron every minute and spawned on demand; skips when disabled or nothing changed.

. /opt/etc/hrenvpn-xray/lib.sh
. /opt/etc/hrenvpn-xray/ops.sh

hx_auto_apply_enabled || exit 0
[ "$(hx_active_stale)" = "true" ] || exit 0

if ! hx_lock; then
    exit 0
fi
hx_auto_apply_tick periodic
rc=$?
hx_unlock
exit "$rc"
