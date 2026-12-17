#!/bin/sh
# Exercise the actual Action entrypoint for profile selection, missing packages and bad config.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' 0
trap 'exit 1' 1 2 15
mkdir -p "$TMP/mod" "$TMP/data" "$TMP/system"
for name in sh awk mkdir rmdir cat chmod cmp cp cut date grep mktemp mv rm sed sort tail touch tr wc; do
  ln -s "$(command -v "$name")" "$TMP/system/$name"
done
for name in action control; do
  sed -e "s|/data/adb/eventguard_v03|$TMP/data|g" \
      -e "s|/system/bin|$TMP/system|g" \
      -e 's|^PATH=.*|PATH=/usr/bin:/bin|' \
      "$ROOT/current/$name.sh" > "$TMP/mod/$name.sh"
done
# This test deliberately stops before restart by making verification fail.
# The separate validate_supervisor.sh covers startup/restart.
echo jar > "$TMP/mod/guard.jar"
printf 'org.example.installed\norg.example.absent\norg.example.wronguser\n' > "$TMP/data/packages.txt"
cat > "$TMP/system/id" <<'STUB'
#!/bin/sh
echo 0
STUB
cat > "$TMP/system/app_process64" <<'STUB'
#!/bin/sh
[ "$3" = validate ] || exit 2
if grep -qx 'android_user=10' "$5"; then echo 'CONFIG_OK packages=2 user=10'
else echo 'FATAL invalid Android user'; exit 1; fi
STUB
cat > "$TMP/system/cmd" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >> "$TMP/cmd.log"
case "\$*" in
  'package list packages -U --user 10 org.example.absent') exit 0;;
  'package list packages -U --user 10 org.example.installed') echo 'package:org.example.installed uid:1010001';;
  'package list packages -U --user 10 org.example.wronguser') echo 'package:org.example.wronguser uid:10001';;
  'appops set --user 10 --uid org.example.installed FINE_LOCATION ignore'|  'appops set --user 10 --uid org.example.installed COARSE_LOCATION ignore') exit 0;;
  'appops get --user 10 --uid org.example.installed FINE_LOCATION') echo 'Uid mode: FINE_LOCATION: ignore';;
  # A package-only ignore is not UID-level protection.
  'appops get --user 10 --uid org.example.installed COARSE_LOCATION') echo 'COARSE_LOCATION: ignore';;
  *) exit 8;;
esac
STUB
chmod +x "$TMP/system/id" "$TMP/system/app_process64" "$TMP/system/cmd"
echo 'android_user=200' > "$TMP/data/settings.properties"
if sh "$TMP/mod/action.sh" > "$TMP/invalid"; then exit 1; fi
grep -q 'invalid configuration' "$TMP/invalid"
[ ! -e "$TMP/cmd.log" ]
[ ! -e "$TMP/data/action.lock" ]
echo 'android_user=10' > "$TMP/data/settings.properties"
if sh "$TMP/mod/action.sh" > "$TMP/apply"; then exit 1; fi
grep -q 'SKIP: org.example.absent is not installed' "$TMP/apply"
grep -q 'applied=0 skipped=1 errors=2' "$TMP/apply"
grep -q 'unexpected app UID for org.example.wronguser' "$TMP/apply"
! grep -q '^appops set .*wronguser' "$TMP/cmd.log"
grep -q 'existing watcher was not restarted' "$TMP/apply"
grep -q 'appops set --user 10 --uid org.example.installed FINE_LOCATION ignore' "$TMP/cmd.log"
[ ! -e "$TMP/data/paused" ]
[ ! -e "$TMP/data/action.lock" ]
echo ACTION_TEST_OK
