#!/system/bin/sh
# Detached root supervisor (KernelSU/APatch/Magisk); no WakeLocks or SELinux changes.
SCRIPT_DIR="$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)"
MODDIR="$(CDPATH= cd -P -- "$SCRIPT_DIR/.." && pwd)"
cd / || exit 1
DATA=/data/adb/eventguard_v03
PIDFILE="$DATA/supervisor.pid"
DAEMONFILE="$DATA/daemon.pid"
LOCK="$DATA/supervisor.lock"
LOG="$DATA/supervisor.log"
FIFO="$DATA/daemon.fifo"
RUN="$DATA/runtime"
unset LD_PRELOAD LD_LIBRARY_PATH CLASSPATH
PATH=/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk
ANDROID_ROOT=/system
ANDROID_DATA=/data
export PATH ANDROID_ROOT ANDROID_DATA
umask 077
/system/bin/mkdir -p "$DATA" || exit 1

IGNORE_DISABLE=0
if [ "$1" = "--ignore-disable" ]; then
  IGNORE_DISABLE=1
fi

is_ours() {
  case "$1" in ''|*[!0-9]*) return 1;; esac
  [ -r "/proc/$1/cmdline" ] || return 1
  /system/bin/tr '\000' '\n' < "/proc/$1/cmdline" | /system/bin/grep -Fxq -- "$2"
}

read_fallback_min() {
  MIN=10
  if [ -r "$DATA/settings.properties" ]; then
    RAW=$(/system/bin/tr -d '\r' < "$DATA/settings.properties" \
      | /system/bin/sed -n 's/^[[:space:]]*fallback_minutes[[:space:]]*=[[:space:]]*//p' \
      | /system/bin/tail -n 1 \
      | /system/bin/sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    case "$RAW" in
      ''|*[!0-9]*) :;;
      *) if [ "$RAW" -ge 1 ] && [ "$RAW" -le 1440 ]; then MIN=$(printf '%s' "$RAW" | /system/bin/sed 's/^0*//'); fi;;
    esac
  fi
  echo "$MIN"
}

LOG_BYTES=0
[ -f "$LOG" ] && LOG_BYTES=$(/system/bin/wc -c < "$LOG" 2>/dev/null)
case "$LOG_BYTES" in ''|*[!0-9]*) LOG_BYTES=0;; esac
if [ "$LOG_BYTES" -gt 32768 ]; then
  /system/bin/tail -c 32768 "$LOG" > "$LOG.1.new" 2>/dev/null
  /system/bin/chmod 600 "$LOG.1.new" 2>/dev/null
  /system/bin/mv -f "$LOG.1.new" "$LOG.1"
  : > "$LOG"
  LOG_BYTES=0
fi
log() {
  MSG="$(/system/bin/date '+%Y-%m-%d %H:%M:%S') $*"
  if [ $((LOG_BYTES + ${#MSG} + 1)) -gt 32768 ]; then
    /system/bin/rm -f "$LOG.1"
    /system/bin/mv -f "$LOG" "$LOG.1"
    LOG_BYTES=0
  fi
  printf '%s\n' "$MSG" >> "$LOG"
  LOG_BYTES=$((LOG_BYTES + ${#MSG} + 1))
}

if ! /system/bin/mkdir "$LOCK" 2>/dev/null; then
  /system/bin/sleep 2
  OLD=$(/system/bin/cat "$PIDFILE" 2>/dev/null)
  is_ours "$OLD" "$MODDIR/bin/supervisor.sh" && exit 0
  /system/bin/rmdir "$LOCK" 2>/dev/null || exit 0
  /system/bin/mkdir "$LOCK" 2>/dev/null || exit 0
fi
printf '%s\n' "$$" > "$PIDFILE"
CHILD=''
LOGGER=''
TIMER=''
# CHILD is our direct child and can still be in the pre-exec shell.
owns_child() {
  [ -n "$CHILD" ] && /system/bin/grep -Eq "^PPid:[[:space:]]+$$$" "/proc/$CHILD/status" 2>/dev/null
}
terminate_child() {
  if owns_child; then
    /system/bin/kill -TERM "$CHILD" 2>/dev/null
    /system/bin/sleep 1
    owns_child && /system/bin/kill -KILL "$CHILD" 2>/dev/null
  fi
}
interruptible_sleep() {
  /system/bin/sleep "$1" &
  TIMER=$!
  wait "$TIMER" 2>/dev/null
  TIMER=''
}
cleanup() {
  trap - 0 1 2 15
  [ -n "$TIMER" ] && /system/bin/kill -TERM "$TIMER" 2>/dev/null
  terminate_child
  [ -n "$LOGGER" ] && /system/bin/kill -TERM "$LOGGER" 2>/dev/null
  [ -n "$CHILD" ] && wait "$CHILD" 2>/dev/null
  [ -n "$LOGGER" ] && wait "$LOGGER" 2>/dev/null
  /system/bin/rm -f "$DAEMONFILE" "$FIFO" "$PIDFILE" "$DATA/ready"
  /system/bin/rmdir "$LOCK" 2>/dev/null
}
trap 'cleanup; exit 0' 1 2 15
trap 'cleanup' 0
log "SUPERVISOR_START pid=$$ ignore_disable=$IGNORE_DISABLE"

while [ "$(/system/bin/getprop sys.boot_completed)" != 1 ]; do
  [ "$IGNORE_DISABLE" -ne 1 ] && [ -e "$MODDIR/disable" ] && exit 0
  [ -e "$MODDIR/remove" ] && exit 0
  [ -e "$DATA/paused" ] && exit 0
  interruptible_sleep 3
done

BACKOFF=5
while :; do
  [ -e "$MODDIR/remove" ] && { log MODULE_REMOVING; exit 0; }
  if [ "$IGNORE_DISABLE" -ne 1 ] && [ -e "$MODDIR/disable" ]; then
    log MODULE_DISABLED
    exit 0
  fi
  [ -e "$DATA/paused" ] && exit 0
  while [ "$(/system/bin/getprop sys.boot_completed)" != 1 ]; do
    [ -e "$MODDIR/remove" ] && { log MODULE_REMOVING; exit 0; }
    [ "$IGNORE_DISABLE" -ne 1 ] && [ -e "$MODDIR/disable" ] && { log MODULE_DISABLED; exit 0; }
    [ -e "$DATA/paused" ] && exit 0
    interruptible_sleep 3
  done
  [ -e "$DATA/paused" ] && exit 0
  if [ ! -s "$MODDIR/guard.jar" ] || [ ! -s "$DATA/packages.txt" ] || [ ! -s "$DATA/settings.properties" ]; then
    log 'ERROR missing core or configuration; retry in 60s'
    interruptible_sleep 60
    continue
  fi
  /system/bin/mkdir -p "$RUN" || { log 'ERROR create RUN directory'; interruptible_sleep 30; continue; }
  /system/bin/chmod 700 "$RUN"
  /system/bin/rm -f "$RUN/guard.jar.tmp"
  if ! /system/bin/cp "$MODDIR/guard.jar" "$RUN/guard.jar.tmp"; then
    log 'ERROR cannot stage dex'; interruptible_sleep 30; continue
  fi
  if ! /system/bin/chmod 444 "$RUN/guard.jar.tmp" ||
     ! /system/bin/mv -f "$RUN/guard.jar.tmp" "$RUN/guard.jar"; then
    /system/bin/rm -f "$RUN/guard.jar.tmp"
    log 'ERROR cannot publish staged dex'; interruptible_sleep 30; continue
  fi

  FALLBACK_MIN=$(read_fallback_min)
  WATCHDOG_SEC=$((FALLBACK_MIN * 60 * 3 + 300))
  [ "$WATCHDOG_SEC" -lt 2400 ] && WATCHDOG_SEC=2400

  if ! /system/bin/cp "$DATA/settings.properties" "$RUN/settings.new" ||
     ! /system/bin/mv -f "$RUN/settings.new" "$RUN/settings.properties"; then
    log 'ERROR cannot snapshot settings'; interruptible_sleep 30; continue
  fi

  /system/bin/rm -f "$FIFO"
  if ! /system/bin/mkfifo "$FIFO"; then
    log 'ERROR FIFO unavailable'; interruptible_sleep 30; continue
  fi
  /system/bin/chmod 600 "$FIFO"
  /system/bin/rm -f "$DATA/heartbeat" "$DATA/heartbeat.tmp" "$DATA/ready"
  /system/bin/sh "$MODDIR/bin/logsink.sh" < "$FIFO" >/dev/null 2>&1 &
  LOGGER=$!
  START=$(/system/bin/date +%s)
  log "DAEMON_START fallback_min=$FALLBACK_MIN watchdog_sec=$WATCHDOG_SEC"
  EVENTGUARD_LOCK_DIR="$RUN" CLASSPATH="$RUN/guard.jar" /system/bin/app_process64 /system/bin local.appopsprobe.EventGuard restore "$DATA/packages.txt" "$RUN/settings.properties" > "$FIFO" 2>&1 &
  CHILD=$!
  printf '%s\n' "$CHILD" > "$DAEMONFILE"

  # The child can still be opening the FIFO before exec. Check liveness, not cmdline.
  while owns_child; do
    [ -e "$DATA/paused" ] && { terminate_child; break; }
    [ -e "$MODDIR/remove" ] && { terminate_child; break; }
    [ "$IGNORE_DISABLE" -ne 1 ] && [ -e "$MODDIR/disable" ] && { terminate_child; break; }
    WAIT_SEC=120
    [ ! -r "$DATA/heartbeat" ] && WAIT_SEC=10
    interruptible_sleep "$WAIT_SEC"
    owns_child || break
    /system/bin/kill -0 "$LOGGER" 2>/dev/null || {
      log 'ERROR LOGSINK_EXIT; restarting daemon'
      terminate_child
      break
    }
    if [ -r "$DATA/heartbeat" ]; then
      LAST=$(/system/bin/cat "$DATA/heartbeat" 2>/dev/null)
      NOW=$(/system/bin/date +%s)
      case "$LAST" in ''|*[!0-9]*) LAST=$NOW;; esac
      if [ $((NOW - LAST)) -gt "$WATCHDOG_SEC" ]; then
        log "WARN WATCHDOG_NO_HEARTBEAT age=$((NOW - LAST))s limit=${WATCHDOG_SEC}s; restarting daemon"
        terminate_child
        break
      fi
    elif [ $(( $(/system/bin/date +%s) - START )) -gt 300 ]; then
      log 'WARN WATCHDOG_NO_INITIAL_HEARTBEAT; restarting daemon'
      terminate_child
      break
    fi
  done
  wait "$CHILD" 2>/dev/null
  RC=$?
  CHILD=''
  /system/bin/rm -f "$DAEMONFILE" "$DATA/ready"
  [ -n "$LOGGER" ] && wait "$LOGGER" 2>/dev/null
  LOGGER=''
  /system/bin/rm -f "$FIFO" "$DATA/ready"
  NOW=$(/system/bin/date +%s)
  UPTIME=$((NOW - START))
  log "DAEMON_EXIT rc=$RC uptime_sec=$UPTIME"
  [ -e "$DATA/paused" ] && continue
  if [ "$UPTIME" -ge 300 ]; then BACKOFF=5; else BACKOFF=$((BACKOFF * 2)); [ "$BACKOFF" -gt 300 ] && BACKOFF=300; fi
  log "RESTART_AFTER ${BACKOFF}s"
  interruptible_sleep "$BACKOFF"
done
