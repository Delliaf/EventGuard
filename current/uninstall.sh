#!/system/bin/sh
MODDIR="$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)"
DATA=/data/adb/eventguard_v03
/system/bin/sh "$MODDIR/control.sh" stop >/dev/null 2>&1
P=$(/system/bin/cat "$DATA/supervisor.pid" 2>/dev/null)
case "$P" in
  ''|*[!0-9]*) :;;
  *)
    if [ -r "/proc/$P/cmdline" ] && /system/bin/tr '\000' ' ' < "/proc/$P/cmdline" | /system/bin/grep -Fq "$MODDIR/bin/supervisor.sh"; then
      /system/bin/kill -TERM "$P" 2>/dev/null
    fi
    ;;
esac
/system/bin/sleep 2
/system/bin/rm -rf /data/local/tmp/eventguard_v03_module
/system/bin/rm -f "$DATA/paused" "$DATA/manual_run"
echo 'Removed EventGuard processes; persistent user data kept at /data/adb/eventguard_v03'
