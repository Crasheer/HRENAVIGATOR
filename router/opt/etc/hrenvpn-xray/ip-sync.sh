#!/bin/sh
# hrenvpn-xray: periodically reconcile pinned outbound IPv4 with current DNS A.
# Run from root crontab; serializes with panel actions via hx_lock.

. /opt/etc/hrenvpn-xray/lib.sh
. /opt/etc/hrenvpn-xray/ops.sh

if ! hx_lock; then
    exit 0
fi
hx_sync_active_ip
rc=$?
hx_unlock
exit "$rc"
