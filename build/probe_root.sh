#!/system/bin/sh
# Read-only Android 14-17 / KernelSU diagnostic probe for EventGuard v0.4.0.
set -eu
unset LD_PRELOAD LD_LIBRARY_PATH CLASSPATH
PATH=/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk
export ANDROID_ROOT=/system ANDROID_DATA=/data PATH
[ "$(/system/bin/id -u)" = 0 ] || { echo 'ERROR: run as root (su)'; exit 1; }

HERE=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
JAR=""
for P in "$HERE/guard.jar" "$HERE/../current/guard.jar" /data/adb/modules/eventguard_v03/guard.jar; do
  [ -s "$P" ] && { JAR="$P"; break; }
done
[ -n "$JAR" ] || { echo 'ERROR: guard.jar not found (build it first).'; exit 1; }

CFG_DIR=""
for D in /data/adb/eventguard_v03 /data/local/tmp/eventguard_v03 "$HERE/../current/config"; do
  [ -s "$D/packages.txt" ] && [ -s "$D/settings.properties" ] && { CFG_DIR="$D"; break; }
done
[ -n "$CFG_DIR" ] || { echo 'ERROR: packages.txt / settings.properties not found.'; exit 1; }

RUN=/data/local/tmp/eventguard_probe_v040
trap '/system/bin/rm -rf "$RUN"' 0
/system/bin/mkdir -p "$RUN"
/system/bin/chmod 700 "$RUN"
/system/bin/cp "$JAR" "$RUN/guard.jar"
/system/bin/chmod 444 "$RUN/guard.jar"
/system/bin/tr -d '\r' < "$CFG_DIR/settings.properties" | /system/bin/grep -v '^[[:space:]]*log_path=' > "$RUN/probe.properties"
echo 'log_path=none' >> "$RUN/probe.properties"

echo '=== ENVIRONMENT ==='
echo "Android: $(/system/bin/getprop ro.build.version.release) (SDK $(/system/bin/getprop ro.build.version.sdk))"
echo "Security patch: $(/system/bin/getprop ro.build.version.security_patch)"
echo "Device: $(/system/bin/getprop ro.product.manufacturer) $(/system/bin/getprop ro.product.model)"
echo "Oplus/ColorOS: $(/system/bin/getprop ro.build.version.oplusrom 2>/dev/null || echo n/a)"
echo "ID/SELinux ctx: $(/system/bin/id) | $(/system/bin/id -Z 2>/dev/null || echo unknown)"
echo "SELinux: $(/system/bin/getenforce)"
echo "KernelSU ksud: $(command -v ksud 2>/dev/null || echo missing)"
echo "setsid: $(command -v setsid 2>/dev/null || echo missing)"
echo "busybox: $(ls /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox 2>/dev/null | head -n 1 || echo none)"
[ -r /data/system/packages.list ] && echo 'packages.list: readable' || echo 'packages.list: NOT readable'

echo '=== RAW cmd appops FORMAT ==='
SAMPLE_PKG=$(/system/bin/tr -d '\r' < "$CFG_DIR/packages.txt" | /system/bin/sed 's/#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//' | /system/bin/grep -E '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$' | /system/bin/head -n 1 || true)
if [ -n "$SAMPLE_PKG" ]; then
  echo "--- cmd appops get --uid $SAMPLE_PKG FINE_LOCATION ---"
  /system/bin/cmd appops get --uid "$SAMPLE_PKG" FINE_LOCATION </dev/null 2>&1 || true
fi

export CLASSPATH="$RUN/guard.jar"
echo '=== CORE SELFTEST ==='
/system/bin/app_process64 /system/bin local.appopsprobe.EventGuard --selftest
echo '=== ANDROID API DUMP ==='
/system/bin/app_process64 /system/bin local.appopsprobe.EventGuard --dump-api
echo '=== BINDER / SHELL READ-ONLY PROBE ==='
/system/bin/app_process64 /system/bin local.appopsprobe.EventGuard probe "$CFG_DIR/packages.txt" "$RUN/probe.properties"
echo 'PROBE_FINISHED_READ_ONLY'
