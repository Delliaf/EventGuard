#!/system/bin/sh
# Root helper: status|is-running|start|stop|restart|apply|logging|logs|probe|dump-api|selftest
MODDIR="$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)"
DATA=/data/adb/eventguard_v03
SUPFILE="$DATA/supervisor.pid"
DAEFILE="$DATA/daemon.pid"
PATH=/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk
export PATH
CR="$(printf '\r')"
[ "$(/system/bin/id -u)" = 0 ] || { echo 'Please run as root: su'; exit 1; }

detect_root_mgr() {
  if [ "$KSU" = true ] || [ -x /data/adb/ksu/bin/ksud ] || [ -x /data/adb/ksud ]; then
    echo 'KernelSU'
  elif [ "$APATCH" = true ] || [ -x /data/adb/ap/bin/apd ]; then
    echo 'APatch'
  elif [ -n "$MAGISK_VER_CODE" ] || [ -x /data/adb/magisk/magisk ]; then
    echo 'Magisk'
  else
    echo 'Standalone/Unknown'
  fi
}

find_setsid() {
  if [ -x /system/bin/setsid ]; then
    echo '/system/bin/setsid'
  elif command -v setsid >/dev/null 2>&1; then
    command -v setsid
  elif [ -x /data/adb/ksu/bin/busybox ]; then
    echo '/data/adb/ksu/bin/busybox setsid'
  elif [ -x /data/adb/ap/bin/busybox ]; then
    echo '/data/adb/ap/bin/busybox setsid'
  elif [ -x /data/adb/magisk/busybox ]; then
    echo '/data/adb/magisk/busybox setsid'
  fi
}

read_prop() {
  KEY=$1
  DEF=$2
  VAL=""
  if [ -r "$DATA/settings.properties" ]; then
    VAL=$(/system/bin/tr -d '\r' < "$DATA/settings.properties" \
      | /system/bin/sed -n "s/^[[:space:]]*${KEY}[[:space:]]*=[[:space:]]*//p" \
      | /system/bin/tail -n 1 \
      | /system/bin/sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  fi
  [ -n "$VAL" ] && printf '%s\n' "$VAL" || printf '%s\n' "$DEF"
}

get_android_user() {
  U=$(read_prop android_user 0)
  case "$U" in
    ''|*[!0-9]*) echo 0;;
    *) if [ "$U" -le 99 ]; then echo "$U"; else echo 0; fi;;
  esac
}

our_proc() {
  case "$1" in ''|*[!0-9]*) return 1;; esac
  [ -r "/proc/$1/cmdline" ] || return 1
  /system/bin/tr '\000' '\n' < "/proc/$1/cmdline" | /system/bin/grep -Fxq -- "$2"
}

sup_pid() {
  P=$(/system/bin/cat "$SUPFILE" 2>/dev/null)
  our_proc "$P" "$MODDIR/bin/supervisor.sh" && printf '%s\n' "$P"
}

daemon_pid() {
  P=$(/system/bin/cat "$DAEFILE" 2>/dev/null)
  our_proc "$P" 'local.appopsprobe.EventGuard' && printf '%s\n' "$P"
}

launch_supervisor() {
  FORCE_ARG=""
  if [ "$1" = "1" ]; then
    /system/bin/mkdir -p "$DATA"
    /system/bin/touch "$DATA/manual_run"
    FORCE_ARG="--ignore-disable"
  else
    /system/bin/rm -f "$DATA/manual_run"
  fi
  SETSID_BIN="$(find_setsid)"
  (
    exec 9>&-
    unset LD_PRELOAD LD_LIBRARY_PATH CLASSPATH
    export ANDROID_ROOT=/system ANDROID_DATA=/data PATH="$PATH"
    if [ -n "$SETSID_BIN" ]; then
      exec $SETSID_BIN /system/bin/sh "$MODDIR/bin/supervisor.sh" $FORCE_ARG </dev/null >/dev/null 2>&1
    else
      exec /system/bin/sh "$MODDIR/bin/supervisor.sh" $FORCE_ARG </dev/null >/dev/null 2>&1
    fi
  ) &
}

status() {
  echo '=== EventGuard v0.4.0-a17.1 ==='
  echo "Android: $(/system/bin/getprop ro.build.version.release 2>/dev/null) (SDK $(/system/bin/getprop ro.build.version.sdk 2>/dev/null))"
  echo "Root manager: $(detect_root_mgr)"
  echo "SELinux: $(/system/bin/getenforce 2>/dev/null)"
  echo "Autostart: $(read_prop autostart false) | Action mode: $(read_prop action_mode apply) | User: $(get_android_user)"
  [ -e "$MODDIR/disable" ] && echo 'Module flag: disable present'
  [ -e "$DATA/manual_only" ] && echo 'Manual-only flag: present'
  [ -e "$DATA/manual_run" ] && echo 'Active run: manual (--ignore-disable)'
  [ -e "$DATA/paused" ] && echo 'Guard: paused'
  S=$(sup_pid); D=$(daemon_pid)
  echo "Supervisor PID: ${S:-not running}"
  echo "EventGuard PID: ${D:-not running}"
  if [ -n "$D" ]; then
    if [ -f "$DATA/ready" ]; then echo 'Last full check: OK'
    else echo 'Last full check: pending or failed'; fi
  fi
  PCNT=0
  if [ -r "$DATA/packages.txt" ]; then
    PCNT=$(/system/bin/tr -d '\r' < "$DATA/packages.txt" \
      | /system/bin/sed 's/#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//' \
      | /system/bin/grep -E '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$' \
      | /system/bin/sort -u | /system/bin/wc -l)
  fi
  echo "Packages (unique valid): ${PCNT:-0}"
  LOGLVL=""
  if [ -r "$DATA/logging.conf" ]; then
    LOGLVL=$(/system/bin/tr -d '\r' < "$DATA/logging.conf" | /system/bin/sed -n 's/^log_level=//p' | /system/bin/head -n 1)
  fi
  echo "Log level: ${LOGLVL:-unknown}"
  if [ -r "$DATA/heartbeat" ]; then
    H=$(/system/bin/cat "$DATA/heartbeat" 2>/dev/null)
    case "$H" in ''|*[!0-9]*) :;; *) echo "Last daemon pulse: $(( $(/system/bin/date +%s) - H )) seconds ago";; esac
  fi
  echo "Settings: $DATA/packages.txt; $DATA/settings.properties; $DATA/logging.conf"
  echo "Logs: $DATA/events.log (and .1), supervisor.log (and .1)"
  echo 'NOTICE: stopping does not reset AppOps or change runtime permissions.'
}

stop() {
  /system/bin/mkdir -p "$DATA"
  /system/bin/touch "$DATA/paused" || return 1
  /system/bin/rm -f "$DATA/manual_run"
  S=$(sup_pid)
  D=$(daemon_pid)
  if [ -n "$S" ]; then
    /system/bin/kill -TERM "$S" 2>/dev/null
  elif [ -n "$D" ]; then
    /system/bin/kill -TERM "$D" 2>/dev/null
  fi
  I=0
  while [ "$I" -lt 50 ]; do
    S=$(sup_pid)
    D=$(daemon_pid)
    [ -z "$S" ] && [ -z "$D" ] && break
    /system/bin/sleep 0.2
    I=$((I + 1))
  done
  if [ -n "$(sup_pid)" ] || [ -n "$(daemon_pid)" ]; then
    echo 'ERROR: previous supervisor/daemon did not stop. Keeping paused.'
    return 1
  fi
  echo 'Guard paused. No runtime permissions altered.'
}

start() {
  FORCE=0
  [ "$1" = "1" ] && FORCE=1
  if [ "$FORCE" -ne 1 ] && [ -e "$MODDIR/disable" ]; then
    echo 'Module is disabled; enable it in Manager or run: start --ignore-disable'
    return 1
  fi
  [ ! -e "$MODDIR/remove" ] || { echo 'Module marked for removal'; return 1; }
  /system/bin/mkdir -p "$DATA"
  /system/bin/rm -f "$DATA/paused" || return 1
  S=$(sup_pid)
  if [ -z "$S" ]; then
    launch_supervisor "$FORCE"
    echo "Supervisor launch requested (detached, force=$FORCE)."
  else
    echo "Supervisor already running (PID $S); daemon will resume automatically."
  fi
}

restart() {
  FORCE=0
  [ "$1" = "1" ] && FORCE=1
  stop || return 1
  start "$FORCE"
}

apply_rules() {
  FORCE=0
  [ "$1" = "1" ] && FORCE=1
  if [ "$FORCE" -ne 1 ] && [ -e "$MODDIR/disable" ]; then
    echo 'ERROR: module is disabled. Enable it or pass --ignore-disable.'
    return 1
  fi
  if [ -e "$MODDIR/remove" ]; then
    echo 'ERROR: module is pending removal.'
    return 1
  fi
  if [ ! -s "$MODDIR/guard.jar" ] || [ ! -r "$DATA/packages.txt" ] || [ ! -r "$DATA/settings.properties" ]; then
    echo 'ERROR: guard.jar or configuration missing. Active protection not interrupted.'
    return 1
  fi
  /system/bin/mkdir -p "$DATA" || return 1
  ACTION_LOCK="$DATA/action.lock"
  if [ "${COMMAND_LOCKED:-0}" = 1 ]; then
    # Clean an old fallback lock left by a killed Action; flock serializes writers.
    /system/bin/rmdir "$ACTION_LOCK" 2>/dev/null || :
  fi
  if ! /system/bin/mkdir "$ACTION_LOCK" 2>/dev/null; then
    echo 'ERROR: another Action is running (or stale action.lock exists).'
    echo "Inspect and clear only if necessary: $ACTION_LOCK"
    return 1
  fi
  SNAPSHOT=""
  NORMAL=""
  SETTINGS=""
  trap '[ -n "$SNAPSHOT" ] && /system/bin/rm -f "$SNAPSHOT"; [ -n "$NORMAL" ] && /system/bin/rm -f "$NORMAL"; [ -n "$SETTINGS" ] && /system/bin/rm -f "$SETTINGS"; /system/bin/rmdir "$ACTION_LOCK" 2>/dev/null' 0
  trap 'exit 130' 2
  trap 'exit 143' 1 15
  umask 077
  SNAPSHOT="$DATA/action_packages.$$"
  if ! /system/bin/cp "$DATA/packages.txt" "$SNAPSHOT"; then
    echo 'ERROR: cannot snapshot packages.txt.'
    /system/bin/rm -f "$SNAPSHOT"
    /system/bin/rmdir "$ACTION_LOCK" 2>/dev/null
    trap - 0 1 2 15
    return 1
  fi
  /system/bin/chmod 600 "$SNAPSHOT"
  NORMAL="$DATA/action_normalized.$$"
  : > "$NORMAL"
  PKG_COUNT=0
  LINE_NO=0
  VALID=1
  while IFS= read -r LINE || [ -n "$LINE" ]; do
    LINE_NO=$((LINE_NO + 1))
    LINE=${LINE%"$CR"}
    LINE=${LINE%%#*}
    PKG=$(printf '%s\n' "$LINE" | /system/bin/sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [ -z "$PKG" ] && continue
    if ! printf '%s\n' "$PKG" | /system/bin/grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$'; then
      echo "ERROR: invalid package name on line $LINE_NO: $PKG"
      VALID=0
      break
    fi
    if /system/bin/grep -Fxq "$PKG" "$NORMAL"; then
      continue
    fi
    PKG_COUNT=$((PKG_COUNT + 1))
    if [ "$PKG_COUNT" -gt 100 ]; then
      echo 'ERROR: maximum is 100 unique application entries.'
      VALID=0
      break
    fi
    printf '%s\n' "$PKG" >> "$NORMAL"
  done < "$SNAPSHOT"
  if [ "$PKG_COUNT" -eq 0 ]; then
    echo 'ERROR: package list is empty.'
    VALID=0
  fi
  if [ "$VALID" -ne 1 ]; then
    echo 'The existing guard was NOT restarted or changed.'
    /system/bin/rm -f "$SNAPSHOT" "$NORMAL"
    /system/bin/rmdir "$ACTION_LOCK" 2>/dev/null
    trap - 0 1 2 15
    return 1
  fi
  if ! /system/bin/cmp -s "$SNAPSHOT" "$DATA/packages.txt"; then
    echo 'ERROR: packages.txt changed during validation. Retry Action.'
    /system/bin/rm -f "$SNAPSHOT" "$NORMAL"
    /system/bin/rmdir "$ACTION_LOCK" 2>/dev/null
    trap - 0 1 2 15
    return 1
  fi

  SETTINGS="$DATA/action_settings.$$"
  if ! /system/bin/cp "$DATA/settings.properties" "$SETTINGS"; then
    echo 'ERROR: cannot snapshot settings.properties; no rules applied.'
    return 1
  fi
  VALID_CONFIG=$(run_java_oneshot validate "$SNAPSHOT" "$SETTINGS" 2>&1) || {
    printf '%s\n' "$VALID_CONFIG"
    echo 'ERROR: invalid configuration; existing guard not changed.'
    return 1
  }
  AUSER=$(printf '%s\n' "$VALID_CONFIG" | /system/bin/sed -n 's/^CONFIG_OK packages=[0-9][0-9]* user=\([0-9][0-9]*\)$/\1/p')
  case "$AUSER" in ''|*[!0-9]*) echo 'ERROR: cannot verify Android user; no rules applied.'; return 1;; esac
  if ! /system/bin/cmp -s "$SETTINGS" "$DATA/settings.properties"; then
    echo 'ERROR: settings.properties changed during validation. Retry Action.'
    return 1
  fi
  echo "Validated $PKG_COUNT unique entries (Android user $AUSER). Applying UID-level FINE/COARSE ignore..."
  APPLIED=0
  SKIPPED=0
  ERRORS=0
  while IFS= read -r PKG; do
    [ -z "$PKG" ] && continue
    PKG_LIST=$(/system/bin/cmd package list packages -U --user "$AUSER" "$PKG" </dev/null 2>&1)
    RC=$?
    if [ "$RC" -ne 0 ] || printf '%s\n' "$PKG_LIST" | /system/bin/grep -Eqv '^package:|^$'; then
      echo "ERROR: cannot check installation of $PKG: $PKG_LIST"
      ERRORS=$((ERRORS + 1))
      continue
    fi
    TARGET=$(printf '%s\n' "$PKG_LIST" | /system/bin/awk -v p="package:$PKG" '$1 == p {print $0}')
    if [ -z "$TARGET" ]; then
      echo "SKIP: $PKG is not installed for Android user $AUSER"
      SKIPPED=$((SKIPPED + 1))
      continue
    fi
    UID_VALUE=$(printf '%s\n' "$TARGET" | /system/bin/awk '{for (i=2; i<=NF; i++) if ($i ~ /^uid:[0-9]+$/) {sub(/^uid:/,"",$i); print $i}}')
    case "$UID_VALUE" in
      ''|*[!0-9]*) UID_VALUE=0;;
    esac
    if ! { [ "$UID_VALUE" -ge "$((AUSER * 100000 + 10000))" ] &&
           [ "$UID_VALUE" -lt "$(((AUSER + 1) * 100000))" ]; }; then
      echo "ERROR: unexpected app UID for $PKG in user $AUSER; not changing AppOps."
      ERRORS=$((ERRORS + 1))
      continue
    fi
    PKG_OK=1
    for OP in FINE_LOCATION COARSE_LOCATION; do
      RESULT=$(/system/bin/cmd appops set --user "$AUSER" --uid "$PKG" "$OP" ignore </dev/null 2>&1)
      RC=$?
      if [ "$RC" -ne 0 ]; then
        echo "ERROR: set $PKG $OP failed (exit $RC): $RESULT"
        PKG_OK=0
        continue
      fi
      RESULT=$(/system/bin/cmd appops get --user "$AUSER" --uid "$PKG" "$OP" </dev/null 2>&1)
      RC=$?
      if [ "$RC" -ne 0 ] || ! printf '%s\n' "$RESULT" | /system/bin/grep -Eiq "^[[:space:]]*Uid[[:space:]]+mode:[[:space:]]*${OP}:[[:space:]]*ignore([[:space:];(]|$)"; then
        echo "ERROR: failed to verify $PKG $OP ignore (exit $RC)"
        PKG_OK=0
      fi
    done
    if [ "$PKG_OK" -eq 1 ]; then
      echo "OK: $PKG (FINE/COARSE ignore)"
      APPLIED=$((APPLIED + 1))
    else
      ERRORS=$((ERRORS + 1))
    fi
  done < "$NORMAL"
  echo "AppOps result: applied=$APPLIED skipped=$SKIPPED errors=$ERRORS"
  if [ "$ERRORS" -ne 0 ]; then
    echo 'ACTION INCOMPLETE: failed to verify AppOps; the existing watcher was not restarted.'
    return 1
  fi
  if ! /system/bin/cmp -s "$SETTINGS" "$DATA/settings.properties" ||
     ! /system/bin/cmp -s "$SNAPSHOT" "$DATA/packages.txt"; then
    echo 'ACTION INCOMPLETE: settings changed during apply; retry before restarting the watcher.'
    return 1
  fi
  echo 'Restarting the event watcher to reload packages.txt...'
  RESTART_OK=1
  if ! restart "$FORCE"; then
    echo 'ERROR: restart failed. Check control.sh status/logs.'
    RESTART_OK=0
  else
    I=0
    READY=0
    while [ "$I" -lt 500 ]; do
      if [ -n "$(daemon_pid)" ] && [ -f "$DATA/ready" ]; then
        READY=1
        break
      fi
      /system/bin/sleep 0.2
      I=$((I + 1))
    done
    if [ "$READY" -eq 1 ]; then
      echo "Watcher READY, EventGuard PID=$(daemon_pid)"
    else
      echo 'ERROR: watcher was not READY within 100 seconds. Check supervisor.log.'
      RESTART_OK=0
    fi
  fi
  /system/bin/rm -f "$SNAPSHOT" "$NORMAL" "$SETTINGS"
  SETTINGS=""
  /system/bin/rmdir "$ACTION_LOCK" 2>/dev/null
  trap - 0 1 2 15
  if [ "$ERRORS" -ne 0 ] || [ "$RESTART_OK" -ne 1 ]; then
    echo 'ACTION INCOMPLETE: see errors above. No Runtime Permissions were modified.'
    return 1
  fi
  echo 'ACTION COMPLETE: AppOps reapplied; package list reloaded.'
  return 0
}

set_log_level() {
  case "$1" in critical|errors|verbose|off) :;; *) echo 'Usage: logging critical|errors|verbose|off'; return 2;; esac
  [ -f "$DATA/logging.conf" ] || { echo 'Missing logging.conf'; return 1; }
  /system/bin/tr -d '\r' < "$DATA/logging.conf" | /system/bin/grep -v '^log_level=' > "$DATA/logging.conf.new" || :
  printf 'log_level=%s\n' "$1" >> "$DATA/logging.conf.new"
  /system/bin/chmod 600 "$DATA/logging.conf.new"
  /system/bin/mv -f "$DATA/logging.conf.new" "$DATA/logging.conf" || return 1
  echo "Logging level set to $1."
  [ -n "$(sup_pid)" ] || return 0
  echo 'Restarting active EventGuard to apply.'
  if [ -e "$DATA/manual_run" ]; then
    restart 1
  else
    restart 0
  fi
}

run_java_oneshot() (
  [ -s "$MODDIR/guard.jar" ] || { echo 'Missing guard.jar'; exit 1; }
  cd / || exit 1
  umask 077
  TMP_RUN=$(/system/bin/mktemp -d "$DATA/probe.XXXXXXXX") || exit 1
  trap '/system/bin/rm -rf -- "$TMP_RUN"' 0
  JAR="$TMP_RUN/guard.jar"
  /system/bin/cp "$MODDIR/guard.jar" "$JAR" || exit 1
  /system/bin/chmod 444 "$JAR" || exit 1
  case "$1" in
    probe)
      # Properties treats ':', '=' and whitespace as separators. Java ignores
      # the supplied log_path entirely in probe/validate mode.
      set -- probe "$DATA/packages.txt" "$DATA/settings.properties";;
  esac
  unset LD_PRELOAD LD_LIBRARY_PATH
  export ANDROID_ROOT=/system ANDROID_DATA=/data CLASSPATH="$JAR"
  /system/bin/app_process64 /system/bin local.appopsprobe.EventGuard "$@" </dev/null
)

run_mutation() (
  umask 077
  /system/bin/mkdir -p "$DATA" || exit 1
  # The kernel releases this lock even when a Manager kills an Action.
  if [ -x /system/bin/flock ]; then
    exec 9>"$DATA/control.lock" || exit 1
    /system/bin/flock -n 9 || { echo 'ERROR: another EventGuard command is running.'; exit 1; }
    COMMAND_LOCKED=1
  fi
  "$@"
)

CMD=${1:-status}
FORCE_FLAG=0
case "${2:-}" in --ignore-disable) FORCE_FLAG=1;; esac
case "${3:-}" in --ignore-disable) FORCE_FLAG=1;; esac

case "$CMD" in
  status) status;;
  is-running) [ -n "$(daemon_pid)" ] && exit 0 || exit 1;;
  stop|pause) run_mutation stop;;
  start|resume) run_mutation start "$FORCE_FLAG";;
  restart) run_mutation restart "$FORCE_FLAG";;
  apply|reapply|reload) run_mutation apply_rules "$FORCE_FLAG";;
  logging) run_mutation set_log_level "$2";;
  logs)
    echo '=== EVENT LOG (latest) ==='
    /system/bin/tail -n 60 "$DATA/events.log" 2>/dev/null
    echo '=== SUPERVISOR LOG (latest) ==='
    /system/bin/tail -n 25 "$DATA/supervisor.log" 2>/dev/null
    ;;
  selftest) run_java_oneshot --selftest;;
  dump-api) run_java_oneshot --dump-api;;
  probe)
    run_java_oneshot --dump-api
    run_java_oneshot probe
    ;;
  *) echo "Usage: sh $MODDIR/control.sh {status|is-running|start|stop|restart|apply|logging LEVEL|logs|probe|dump-api|selftest} [--ignore-disable]"; exit 2;;
esac
