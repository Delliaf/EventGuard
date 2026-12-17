#!/system/bin/sh
# Boot hook for KernelSU / APatch / Magisk. Never blocks Android boot.
MODDIR="$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)"
DATA=/data/adb/eventguard_v03
[ -e "$MODDIR/disable" ] && exit 0
[ -e "$MODDIR/remove" ] && exit 0
[ -e "$DATA/paused" ] && exit 0
[ -e "$DATA/manual_only" ] && exit 0

AUTOSTART=false
if [ -r "$DATA/settings.properties" ]; then
  VAL=$(/system/bin/tr -d '\r' < "$DATA/settings.properties" \
    | /system/bin/sed -n 's/^[[:space:]]*autostart[[:space:]]*=[[:space:]]*//p' \
    | /system/bin/tail -n 1 \
    | /system/bin/sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | /system/bin/tr 'A-Z' 'a-z')
  [ -n "$VAL" ] && AUTOSTART=$VAL
fi
[ "$AUTOSTART" = "true" ] || exit 0

/system/bin/sh "$MODDIR/control.sh" start >/dev/null 2>&1
exit 0
