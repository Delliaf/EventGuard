#!/bin/sh
# Use ONLY a disposable Android 17 emulator where adb root is supported.
# Never use this script on a physical or daily-use device.
set -eu
[ "$#" -eq 1 ] || { echo "Usage: $0 dist/guard.jar" >&2; exit 2; }
JAR=$1
[ -s "$JAR" ]
[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r')" = 1 ] || { echo 'Emulator required'; exit 2; }
[ "$(adb shell getprop ro.build.version.sdk | tr -d '\r')" = 37 ] || { echo 'Android API 37 required'; exit 2; }
adb root
adb wait-for-device
[ "$(adb shell id -u | tr -d '\r')" = 0 ] || { echo 'adb root required'; exit 2; }
SDK=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
BT="$SDK/build-tools/35.0.0"
PKG=org.eventguard.smoketest
RUN=/data/local/tmp/eventguard-api37-smoke-$$
TMP=$(mktemp -d)
INSTALLED=0
guard_started=0
cleanup() {
  if [ "$guard_started" = 1 ]; then
    adb shell "if [ -f '$RUN/pid' ]; then kill \$(cat '$RUN/pid') 2>/dev/null || true; fi" || :
    adb shell cat "$RUN/guard.log" || :
  fi
  [ "$INSTALLED" = 0 ] || adb uninstall "$PKG" >/dev/null || :
  adb shell rm -rf "$RUN" || :
  rm -rf "$TMP"
}
[ -z "$(adb shell pm list packages "$PKG" | tr -d '\r')" ] || { rm -rf "$TMP"; echo 'Fixture already installed'; exit 2; }
trap cleanup 0
trap 'exit 1' 1 2 15
cat > "$TMP/AndroidManifest.xml" <<MANIFEST
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="$PKG">
  <uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION"/>
  <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION"/>
  <application android:hasCode="false"/>
</manifest>
MANIFEST
"$BT/aapt2" link --manifest "$TMP/AndroidManifest.xml" --min-sdk-version 34 --target-sdk-version 35 \
  -I "$SDK/platforms/android-35/android.jar" -o "$TMP/unsigned.apk"
keytool -genkeypair -keystore "$TMP/test.jks" -storepass testonly -keypass testonly -alias smoke \
  -keyalg RSA -keysize 2048 -validity 1 -dname CN=EventGuard-Smoke >/dev/null 2>&1
"$BT/apksigner" sign --ks "$TMP/test.jks" --ks-pass pass:testonly --out "$TMP/fixture.apk" "$TMP/unsigned.apk"
adb install -g "$TMP/fixture.apk"
INSTALLED=1
adb shell "mkdir -p '$RUN' && chmod 700 '$RUN'"
adb push "$JAR" "$RUN/guard.jar"
printf '%s\n' "$PKG" org.eventguard.absent > "$TMP/packages.txt"
printf 'android_user=0\nbackend=auto\nfallback_minutes=10\n' > "$TMP/settings.properties"
adb push "$TMP/packages.txt" "$TMP/settings.properties" "$RUN/"
adb shell chmod 444 "$RUN/guard.jar"
EG="EVENTGUARD_LOCK_DIR=$RUN CLASSPATH=$RUN/guard.jar /system/bin/app_process64 -Djava.io.tmpdir=$RUN /system/bin local.appopsprobe.EventGuard"
adb shell "$EG --selftest" | tee "$TMP/selftest"
grep -q SELFTEST_OK "$TMP/selftest"
adb shell "$EG --test-package-watch" | tee "$TMP/watch"
grep -q PACKAGE_WATCH_TEST_OK "$TMP/watch"
adb shell "$EG probe '$RUN/packages.txt' '$RUN/settings.properties'" > "$TMP/probe"
cat "$TMP/probe"
grep -q 'PROBE_COMPLETE read_only=true checked=1 failed=0' "$TMP/probe"
permissions() {
  # Compare the granted state, not Android's independent bookkeeping flags.
  adb shell dumpsys package "$PKG" | tr -d '\r' |
    sed -nE 's/^[[:space:]]*(android\.permission\.ACCESS_(COARSE|FINE)_LOCATION: granted=(true|false)).*$/\1/p' | sort
}
permissions > "$TMP/before"
[ "$(grep -c 'granted=true' "$TMP/before")" -eq 2 ]
guard_started=1
adb shell "($EG restore '$RUN/packages.txt' '$RUN/settings.properties' </dev/null >'$RUN/guard.log' 2>&1 & echo \$! > '$RUN/pid')"
wait_log() {
  i=0
  until adb shell "grep -Eq '$1' '$RUN/guard.log'"; do
    i=$((i + 1))
    [ "$i" -lt 45 ] || { echo "Timed out: $1" >&2; return 1; }
    sleep 1
  done
}
is_ignored() {
  adb shell cmd appops get --user 0 --uid "$PKG" "$1" | tr -d '\r' |
    grep -Eq "Uid[[:space:]]+mode:[[:space:]]*$1:[[:space:]]*ignore([[:space:];(]|$)"
}
wait_log 'READY mode=restore '
wait_log 'PACKAGE_WATCH_ACTIVE '
is_ignored COARSE_LOCATION
is_ignored FINE_LOCATION
# Require a fresh callback recovery, not a RESTORED line from initial setup.
adb shell cmd appops set --user 0 --uid "$PKG" FINE_LOCATION allow
wait_log 'RESTORED org.eventguard.smoketest .*trigger=callback_'
is_ignored FINE_LOCATION
permissions > "$TMP/after-appops"
diff -u "$TMP/before" "$TMP/after-appops"
# Exercise PM enabled-state persistence independently of OEM freeze methods.
adb shell pm disable-user --user 0 "$PKG"
wait_log 'PACKAGE_RECHECK '
adb shell pm enable --user 0 "$PKG"
permissions > "$TMP/after"
diff -u "$TMP/before" "$TMP/after"
echo ANDROID17_SMOKE_OK
