#!/bin/sh
# Exercise real shell supervisor logic on a host with disposable Android command stand-ins.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
SUP=
cleanup() {
  if [ -n "$SUP" ]; then kill "$SUP" 2>/dev/null || :; wait "$SUP" 2>/dev/null || :; fi
  rm -rf "$TMP"
}
trap cleanup 0
trap 'exit 1' 1 2 15
mkdir -p "$TMP/mod/bin" "$TMP/data" "$TMP/system"
for name in sh mkdir rmdir cat chmod cp cut date grep kill mkfifo mv rm sed tail tr wc; do
  ln -s "$(command -v "$name")" "$TMP/system/$name"
done
# Some shells report kill as a builtin.
rm -f "$TMP/system/kill"
ln -s /bin/kill "$TMP/system/kill"
for SCRIPT in supervisor logsink; do
  sed -e "s|/data/adb/eventguard_v03|$TMP/data|g" \
      -e "s|/system/bin|$TMP/system|g" \
      -e 's|^PATH=.*|PATH=/usr/bin:/bin|' \
      "$ROOT/current/bin/$SCRIPT.sh" > "$TMP/mod/bin/$SCRIPT.sh"
done
printf 'a.b\n' > "$TMP/data/packages.txt"
printf 'fallback_minutes=09\n' > "$TMP/data/settings.properties"
printf 'fake jar\n' > "$TMP/mod/guard.jar"
cat > "$TMP/system/sleep" <<'STUB'
#!/bin/sh
case "$1" in
  120) exec /bin/sleep 120;;
  *) exec /bin/sleep 0.1;;
esac
STUB
cat > "$TMP/system/getprop" <<STUB
#!/bin/sh
cat "$TMP/boot"
STUB
cat > "$TMP/system/app_process64" <<STUB
#!/bin/sh
[ "\$PWD" = / ] || exit 139
printf '%s\n' "\$CLASSPATH" >> "$TMP/starts"
if [ ! -e "$TMP/boot_once" ]; then
  touch "$TMP/boot_once"
  echo 0 > "$TMP/boot"
  exit 10
fi
printf '2026-12-17 01:00:00.000 READY mode=restore\n'
exec /bin/sleep 120
STUB
chmod +x "$TMP/system/sleep" "$TMP/system/getprop" "$TMP/system/app_process64"
wait_for() {
  c=0
  until "$@"; do
    c=$((c + 1))
    [ "$c" -lt 100 ] || { cat "$TMP/data/supervisor.log" >&2; return 1; }
    sleep 0.05
  done
}
echo 0 > "$TMP/boot"
sh "$TMP/mod/bin/supervisor.sh" &
SUP=$!
wait_for test -f "$TMP/data/supervisor.pid"
[ ! -e "$TMP/starts" ]
echo 1 > "$TMP/boot"
wait_for grep -q 'DAEMON_EXIT rc=10' "$TMP/data/supervisor.log"
[ "$(wc -l < "$TMP/starts")" -eq 1 ]
[ ! -e "$TMP/data/ready" ]
echo 1 > "$TMP/boot"
wait_for test -f "$TMP/data/ready"
[ "$(wc -l < "$TMP/starts")" -eq 2 ]
grep -Fxq "$TMP/data/runtime/guard.jar" "$TMP/starts"
grep -q 'fallback_min=9' "$TMP/data/supervisor.log"
DAEMON=$(cat "$TMP/data/daemon.pid")
touch "$TMP/data/paused"
kill -TERM "$SUP"
wait_for test ! -f "$TMP/data/supervisor.pid"
wait "$SUP"
SUP=
! kill -0 "$DAEMON" 2>/dev/null
test ! -f "$TMP/data/ready"
test ! -e "$TMP/data/daemon.fifo"
echo SUPERVISOR_TEST_OK
