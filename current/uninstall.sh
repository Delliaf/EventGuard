#!/system/bin/sh
MODDIR="$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)"
DATA=/data/adb/eventguard_v03
if ! /system/bin/sh "$MODDIR/control.sh" stop; then
  echo 'EventGuard stop not confirmed; retaining pause marker and runtime files.'
  exit 1
fi
/system/bin/rm -rf -- "$DATA/runtime"
/system/bin/rm -f "$DATA/manual_run"
echo 'EventGuard stopped; persistent settings and pause marker kept at /data/adb/eventguard_v03'
