#!/bin/sh
# hrenvpn-xray: periodic automatic subscription refresh.
# Run from cron every minute; refreshes when enabled and due.
# Manual refresh stays in api.sh; both share the sub-refresh lock.

. /opt/etc/hrenvpn-xray/lib.sh
. /opt/etc/hrenvpn-xray/ops.sh

hx_sub_auto_due || exit 0

if ! hx_refresh_lock_acquire; then
    exit 0
fi
printf '%s\n' auto > "$HX_RUN/sub-refresh.lock/kind" 2>/dev/null

# Re-check after acquiring the lock: settings or the schedule may have changed.
if ! hx_sub_auto_due; then
    hx_refresh_lock_release
    exit 0
fi

start_req=$(jq -r '.sub_auto.run_requested // 0' "$HX_STATE" 2>/dev/null)
case "$start_req" in ''|*[!0-9]*) start_req=0 ;; esac
subcnt=$(jq -r '.subscriptions | length' "$HX_STATE" 2>/dev/null)
case "$subcnt" in ''|*[!0-9]*) subcnt=0 ;; esac

REFRESH_JSON=""
hx_subs_refresh ""
rc=$?
if [ "$rc" = "1" ]; then
    hx_refresh_lock_release
    exit 0
fi
if [ "$rc" = "3" ]; then
    hx_refresh_lock_release
    hx_log "subscription auto refresh deferred: state lock busy"
    exit 0
fi

_sum=""
if [ "$rc" = "0" ] && [ -n "$REFRESH_JSON" ]; then
    _sum=$(printf '%s' "$REFRESH_JSON" | jq -c '
        (.results // []) as $r |
        ($r | map(select(.ok == true)) | length) as $ok |
        ($r | map(select(.ok != true)) | length) as $fail |
        ($r | map(select(.ok != true) | (.error // "ошибка обновления")) | unique | join("; ") | .[0:300]) as $err |
        {
          last_status: (if $fail == 0 and $ok > 0 then "ok"
                        elif $ok > 0 then "partial"
                        elif ($r | length) == 0 then "empty"
                        else "error" end),
          last_error: $err,
          last_ok: $ok,
          last_fail: $fail,
          last_total: ($r | length),
          last_run: (.ts // 0)
        }' 2>/dev/null)
fi
if [ -z "$_sum" ]; then
    _emsg=$(printf '%s' "$REFRESH_JSON" | jq -r '.error // ""' 2>/dev/null)
    [ -n "$_emsg" ] || _emsg="Не удалось обновить подписки"
    _emsg=$(printf '%s' "$_emsg" | tr '\r\n' '  ' | cut -c1-300)
    _sum=$(jq -cn --arg e "$_emsg" --argjson total "$subcnt" --argjson ts "$(now_ts)" \
        '{last_status:"error", last_error:$e, last_ok:0, last_fail:$total, last_total:$total, last_run:$ts}')
fi

save_ok=0
if [ -n "$_sum" ] && hx_lock; then
    if jq --argjson sum "$_sum" --argjson sreq "$start_req" '
        .sub_auto = ((.sub_auto // {}) + $sum + {
          last_trigger: (if $sreq > 0 then "requested" else "schedule" end),
          run_requested: (if ((.sub_auto.run_requested // 0) > 0 and (.sub_auto.run_requested // 0) != $sreq) then .sub_auto.run_requested else 0 end)
        })' "$HX_STATE" | hx_state_save; then
        save_ok=1
    fi
    hx_unlock
fi
hx_refresh_lock_release

_st=$(printf '%s' "$_sum" | jq -r '.last_status // "error"' 2>/dev/null)
_ok=$(printf '%s' "$_sum" | jq -r '.last_ok // 0' 2>/dev/null)
_fail=$(printf '%s' "$_sum" | jq -r '.last_fail // 0' 2>/dev/null)
hx_log "subscription auto refresh done status=$_st ok=$_ok fail=$_fail saved=$save_ok"
[ "$save_ok" = "1" ] || exit 1
exit 0
