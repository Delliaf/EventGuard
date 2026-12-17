#!/system/bin/sh
# Receives Java stdout/stderr from supervisor's private FIFO.
DATA=/data/adb/eventguard_v03
CFG="$DATA/logging.conf"
LOG="$DATA/events.log"
LEVEL=critical
LIMIT=65536
CR="$(printf '\r')"
if [ -r "$CFG" ]; then
  while IFS='=' read -r K V || [ -n "$K" ]; do
    K=${K%"$CR"}
    V=${V%"$CR"}
    case "$K" in
      log_level) case "$V" in critical|verbose|errors|off) LEVEL=$V;; esac;;
      max_kb) case "$V" in ''|*[!0-9]*) : ;; *) if [ "$V" -ge 16 ] && [ "$V" -le 1024 ]; then LIMIT=$((V * 1024)); fi;; esac;;
    esac
  done < "$CFG"
fi
BYTES=0
[ -f "$LOG" ] && BYTES=$(/system/bin/wc -c < "$LOG" 2>/dev/null)
case "$BYTES" in ''|*[!0-9]*) BYTES=0;; esac
rotate() {
  /system/bin/rm -f "$LOG.1"
  [ -f "$LOG" ] && /system/bin/mv "$LOG" "$LOG.1"
  BYTES=0
}
if [ "$BYTES" -gt "$LIMIT" ]; then
  /system/bin/tail -c "$LIMIT" "$LOG" > "$LOG.1.new" 2>/dev/null
  /system/bin/chmod 600 "$LOG.1.new" 2>/dev/null
  /system/bin/mv -f "$LOG.1.new" "$LOG.1"
  : > "$LOG"
  BYTES=0
fi
while IFS= read -r LINE || [ -n "$LINE" ]; do
  LINE=${LINE%"$CR"}
  EVENT=${LINE#* }
  EVENT=${EVENT#* }
  case "$EVENT" in
    'HEALTH_CHECK_OK '*|'READY mode='*) : > "$DATA/ready";;
    'WARNING HEALTH_CHECK_FAILED '*|'WARNING INITIAL_PASS_FAILED '*|'WARNING TARGET_CHECK_FAILED '*|'FATAL '*) /system/bin/rm -f "$DATA/ready";;
  esac
  case "$EVENT" in
    'HEALTH_CHECK_OK '*|'READY mode='*|'FALLBACK_COMPLETE '*|'WARNING INITIAL_PASS_FAILED '*)
      /system/bin/date +%s > "$DATA/heartbeat.tmp" 2>/dev/null && /system/bin/mv -f "$DATA/heartbeat.tmp" "$DATA/heartbeat" 2>/dev/null
      ;;
  esac
  SAVE=0
  case "$LEVEL" in
    verbose) SAVE=1;;
    critical)
      case "$LINE" in
        *' ALERT '*|*' RESTORED '*|*' ERROR '*|*' WARNING '*|*' WARN '*|*' FATAL '*|*' UID_CHANGED '*|*' UNRESOLVED '*|*' DIRECT_NO_EFFECT '*) SAVE=1;;
      esac
      ;;
    errors)
      case "$LINE" in
        *' ERROR '*|*' WARNING '*|*' WARN '*|*' FATAL '*|*' UNRESOLVED '*) SAVE=1;;
      esac
      ;;
  esac
  if [ "$SAVE" = 1 ]; then
    SIZE=${#LINE}
    [ "$SIZE" -gt 2048 ] && LINE=$(printf '%s' "$LINE" | /system/bin/cut -c 1-2048)
    SIZE=${#LINE}
    [ $((BYTES + SIZE + 1)) -ge "$LIMIT" ] && rotate
    printf '%s\n' "$LINE" >> "$LOG" 2>/dev/null
    BYTES=$((BYTES + SIZE + 1))
  fi
done
