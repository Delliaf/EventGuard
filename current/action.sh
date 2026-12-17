#!/system/bin/sh
# Action button for KernelSU / APatch / Magisk Manager.
MODDIR="$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)"
DATA=/data/adb/eventguard_v03
ACTION_MODE=apply
if [ -r "$DATA/settings.properties" ]; then
  VAL=$(/system/bin/tr -d '\r' < "$DATA/settings.properties" \
    | /system/bin/sed -n 's/^[[:space:]]*action_mode[[:space:]]*=[[:space:]]*//p' \
    | /system/bin/tail -n 1 \
    | /system/bin/sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | /system/bin/tr 'A-Z' 'a-z')
  case "$VAL" in apply|toggle) ACTION_MODE=$VAL;; esac
fi

if [ "$ACTION_MODE" = "toggle" ] && /system/bin/sh "$MODDIR/control.sh" is-running >/dev/null 2>&1; then
  echo 'EventGuard v0.4.0 - Stopping (toggle mode)'
  /system/bin/sh "$MODDIR/control.sh" stop
  exit $?
fi

echo 'EventGuard v0.4.0 - Apply and reload'
/system/bin/sh "$MODDIR/control.sh" apply
exit $?
