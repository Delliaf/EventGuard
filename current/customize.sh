# Sourced by KernelSU / APatch / Magisk module installer.
[ "$BOOTMODE" = true ] || abort '! Install inside KernelSU/APatch/Magisk Manager (not recovery).'
[ "$ARCH" = arm64 ] || abort '! This build is for arm64.'
case "$API" in
  ''|*[!0-9]*) abort "! Cannot detect Android API level: $API";;
esac
[ "$API" -ge 34 ] || abort "! Minimum supported level is Android 14 (API 34), detected API $API."
if [ "$API" -ge 35 ]; then
  ui_print "! Verify this build on your Android API $API / root manager."
  ui_print "! Run 'su -c \"sh /data/adb/modules/eventguard_v03/control.sh probe\"' before relying on protection."
fi

if [ "$KSU" = true ]; then
  ui_print "- Root manager: KernelSU (${KSU_VER:-unknown})"
elif [ "$APATCH" = true ]; then
  ui_print "- Root manager: APatch (${APATCH_VER:-unknown})"
elif [ -n "$MAGISK_VER_CODE" ]; then
  ui_print "- Root manager: Magisk ($MAGISK_VER_CODE)"
else
  ui_print "- Root manager: unknown (generic installer)"
fi

[ -x /system/bin/app_process64 ] || abort '! /system/bin/app_process64 is missing.'
[ -x /system/bin/cmd ] || abort '! /system/bin/cmd is missing.'
SELINUX_STATE="$(/system/bin/getenforce 2>/dev/null || getenforce 2>/dev/null || true)"
SELINUX_STATE="$(printf '%s' "$SELINUX_STATE" | /system/bin/tr -d '\r\n ')"
if [ -z "$SELINUX_STATE" ] && [ -r /sys/fs/selinux/enforce ]; then
  case "$(/system/bin/cat /sys/fs/selinux/enforce 2>/dev/null)" in
    1) SELINUX_STATE=Enforcing;;
    0) SELINUX_STATE=Permissive;;
  esac
fi
if [ "$SELINUX_STATE" = Enforcing ]; then
  ui_print '- SELinux: Enforcing'
else
  ui_print "! WARNING: SELinux state is '${SELINUX_STATE:-unknown}' (expected Enforcing)."
  ui_print '! Module never alters SELinux; continuing installation.'
fi
[ -s "$MODPATH/guard.jar" ] || abort '! Bundled guard.jar is missing.'

if [ -s "$MODPATH/guard.jar.sha256" ] && [ -x /system/bin/sha256sum ]; then
  EXPECTED=$(/system/bin/tr -d ' \t\r\n' < "$MODPATH/guard.jar.sha256")
  GOT=$(/system/bin/sha256sum "$MODPATH/guard.jar" | /system/bin/cut -d ' ' -f 1)
  [ "$GOT" = "$EXPECTED" ] || abort '! guard.jar SHA-256 mismatch: aborting.'
  ui_print '- Verified guard.jar SHA-256'
else
  ui_print '! Note: guard.jar.sha256 not bundled (skipping hash check).'
fi

DATA=/data/adb/eventguard_v03
/system/bin/mkdir -p "$DATA" || abort '! Persistent data directory cannot be created.'
/system/bin/chmod 700 "$DATA"
for ITEM in packages.txt settings.properties logging.conf; do
  if [ ! -e "$DATA/$ITEM" ]; then
    /system/bin/cp "$MODPATH/config/$ITEM" "$DATA/$ITEM" || abort "! Failed to create $ITEM"
    ui_print "- Created $ITEM"
  else
    ui_print "- Preserved existing $ITEM"
  fi
  /system/bin/chmod 600 "$DATA/$ITEM"
  /system/bin/rm -f "$MODPATH/config/$ITEM"
  /system/bin/ln -s "$DATA/$ITEM" "$MODPATH/config/$ITEM" || abort "! Failed to link $ITEM"
done

/system/bin/chmod 444 "$MODPATH/guard.jar"
/system/bin/chmod 755 "$MODPATH/service.sh" "$MODPATH/action.sh" "$MODPATH/uninstall.sh" "$MODPATH/control.sh" "$MODPATH/bin/supervisor.sh" "$MODPATH/bin/logsink.sh"
ui_print '- Default mode: manual start (autostart=false in new settings.properties)'
ui_print '- Existing settings.properties kept unchanged; add autostart=false to disable boot start.'
ui_print '- Runtime permissions and SELinux are never modified.'
