#!/bin/sh
# Repository validation checks for EventGuard v0.4.0 (runs in CI and locally).
set -eu

REPO_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd)
cd "$REPO_ROOT"

FAIL=0
ok()   { printf '[OK] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; FAIL=1; }

echo '=== 1. Check LF line endings (no CR bytes) ==='
CR_FILES=""
for F in \
  current/source/EventGuard.java \
  build/EventGuard.java \
  current/customize.sh \
  current/service.sh \
  current/action.sh \
  current/control.sh \
  current/uninstall.sh \
  current/bin/supervisor.sh \
  current/bin/logsink.sh \
  build/build_in_termux.sh \
  build/probe_root.sh \
  tests/validate_repo.sh \
  tests/validate_java_cli.sh \
  tests/validate_log_readiness.sh \
  tests/validate_supervisor.sh \
  tests/validate_action.sh \
  tests/android17_smoke.sh \
  tests/package_module.py \
  current/module.prop \
  current/config/packages.txt \
  current/config/settings.properties \
  current/config/logging.conf \
  .gitattributes \
  .gitignore \
  .github/workflows/ci-build.yml
do
  if [ ! -f "$F" ]; then
    fail "Missing required file: $F"
    continue
  fi
  CR_COUNT=$(LC_ALL=C tr -d -c '\015' < "$F" | wc -c | tr -d ' ')
  if [ "$CR_COUNT" -gt 0 ]; then
    fail "CRLF detected in $F ($CR_COUNT CR bytes; must be LF)"
    CR_FILES="$CR_FILES $F"
  fi
done
[ -z "$CR_FILES" ] && ok 'All checked text/script/config files use LF line endings'

echo '=== 2. Check Java source synchronization ==='
if cmp -s current/source/EventGuard.java build/EventGuard.java; then
  ok 'current/source/EventGuard.java matches build/EventGuard.java'
else
  fail 'current/source/EventGuard.java differs from build/EventGuard.java'
fi

echo '=== 3. Check shell syntax (sh -n) ==='
for S in \
  current/customize.sh \
  current/service.sh \
  current/action.sh \
  current/control.sh \
  current/uninstall.sh \
  current/bin/supervisor.sh \
  current/bin/logsink.sh \
  build/build_in_termux.sh \
  build/probe_root.sh \
  tests/validate_repo.sh \
  tests/validate_java_cli.sh \
  tests/validate_log_readiness.sh
do
  if sh -n "$S"; then
    ok "sh -n $S"
  else
    fail "Syntax error in $S"
  fi
done

echo '=== 4. Check current/module.prop ==='
for KEY in id name version versionCode description; do
  VAL=$(sed -n "s/^${KEY}=//p" current/module.prop | head -n 1)
  if [ -n "$VAL" ]; then
    ok "module.prop ${KEY}=${VAL}"
  else
    fail "module.prop missing or empty key: $KEY"
  fi
done
VCODE=$(sed -n 's/^versionCode=//p' current/module.prop | head -n 1)
case "$VCODE" in
  ''|*[!0-9]*) fail "module.prop versionCode must be numeric: '$VCODE'";;
  *) ok "module.prop versionCode is numeric ($VCODE)";;
esac

echo '=== 5. Check current/skip_mount ==='
if [ -f current/skip_mount ]; then
  ok 'current/skip_mount present (KernelSU safe)'
else
  fail 'current/skip_mount missing'
fi

echo '=== 6. Check current/config/packages.txt ==='
PKG_VALID=1
PKG_LIST=$(mktemp)
trap 'rm -f "$PKG_LIST"' 0
LINE_NO=0
while IFS= read -r LINE || [ -n "$LINE" ]; do
  LINE_NO=$((LINE_NO + 1))
  CLEAN=${LINE%%#*}
  PKG=$(printf '%s\n' "$CLEAN" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  [ -z "$PKG" ] && continue
  if ! printf '%s\n' "$PKG" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$'; then
    fail "Invalid package name on line $LINE_NO of packages.txt: $PKG"
    PKG_VALID=0
    continue
  fi
  if ! grep -Fxq "$PKG" "$PKG_LIST"; then
    printf '%s\n' "$PKG" >> "$PKG_LIST"
  fi
done < current/config/packages.txt
PKG_COUNT=$(wc -l < "$PKG_LIST" | tr -d ' ')
if [ "$PKG_COUNT" -lt 1 ] || [ "$PKG_COUNT" -gt 100 ]; then
  fail "packages.txt must contain 1..100 unique packages (got $PKG_COUNT)"
  PKG_VALID=0
fi
[ "$PKG_VALID" -eq 1 ] && ok "packages.txt valid ($PKG_COUNT unique packages)"

echo '=== 7. Check current/config/settings.properties ==='
SET_VALID=1
LINE_NO=0
while IFS= read -r LINE || [ -n "$LINE" ]; do
  LINE_NO=$((LINE_NO + 1))
  TRIM=$(printf '%s\n' "$LINE" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  [ -z "$TRIM" ] && continue
  case "$TRIM" in
    \#*|!*) continue;;
  esac
  case "$TRIM" in
    *=*) :;;
    *) fail "Malformed line $LINE_NO in settings.properties (missing '='): $TRIM"; SET_VALID=0; continue;;
  esac
  KEY=$(printf '%s\n' "$TRIM" | sed 's/[[:space:]]*=.*$//')
  VAL=$(printf '%s\n' "$TRIM" | sed 's/^[^=]*=[[:space:]]*//')
  case "$KEY" in
    fallback_minutes)
      case "$VAL" in
        ''|*[!0-9]*) fail "fallback_minutes must be integer 1..1440: $VAL"; SET_VALID=0;;
        *) if [ "$VAL" -lt 1 ] || [ "$VAL" -gt 1440 ]; then fail "fallback_minutes out of range: $VAL"; SET_VALID=0; fi;;
      esac;;
    max_retries)
      case "$VAL" in
        ''|*[!0-9]*) fail "max_retries must be integer 1..5: $VAL"; SET_VALID=0;;
        *) if [ "$VAL" -lt 1 ] || [ "$VAL" -gt 5 ]; then fail "max_retries out of range: $VAL"; SET_VALID=0; fi;;
      esac;;
    android_user)
      case "$VAL" in
        ''|*[!0-9]*) fail "android_user must be integer 0..99: $VAL"; SET_VALID=0;;
        *) if [ "$VAL" -lt 0 ] || [ "$VAL" -gt 99 ]; then fail "android_user out of range: $VAL"; SET_VALID=0; fi;;
      esac;;
    log_max_kb)
      case "$VAL" in
        ''|*[!0-9]*) fail "log_max_kb must be integer 16..1024: $VAL"; SET_VALID=0;;
        *) if [ "$VAL" -lt 16 ] || [ "$VAL" -gt 1024 ]; then fail "log_max_kb out of range: $VAL"; SET_VALID=0; fi;;
      esac;;
    backend)
      case "$VAL" in auto|shell|direct) :;; *) fail "Invalid backend: $VAL"; SET_VALID=0;; esac;;
    autostart)
      case "$VAL" in true|false) :;; *) fail "Invalid autostart: $VAL"; SET_VALID=0;; esac;;
    action_mode)
      case "$VAL" in apply|toggle) :;; *) fail "Invalid action_mode: $VAL"; SET_VALID=0;; esac;;
    log_level)
      case "$VAL" in critical|errors|verbose|off) :;; *) fail "Invalid log_level: $VAL"; SET_VALID=0;; esac;;
  esac
done < current/config/settings.properties
[ "$SET_VALID" -eq 1 ] && ok 'settings.properties valid'

echo '=== 8. Check current/config/logging.conf ==='
LOG_VALID=1
LVL=$(sed -n 's/^log_level=//p' current/config/logging.conf | head -n 1)
case "$LVL" in critical|errors|verbose|off) :;; *) fail "Invalid logging.conf log_level: $LVL"; LOG_VALID=0;; esac
MKB=$(sed -n 's/^max_kb=//p' current/config/logging.conf | head -n 1)
case "$MKB" in
  ''|*[!0-9]*) fail "Invalid logging.conf max_kb: $MKB"; LOG_VALID=0;;
  *) if [ "$MKB" -lt 16 ] || [ "$MKB" -gt 1024 ]; then fail "logging.conf max_kb out of range: $MKB"; LOG_VALID=0; fi;;
esac
[ "$LOG_VALID" -eq 1 ] && ok "logging.conf valid (log_level=$LVL, max_kb=$MKB)"

if [ "$FAIL" -ne 0 ]; then
  echo 'REPO VALIDATION FAILED' >&2
  exit 1
fi
sh tests/validate_log_readiness.sh
sh tests/validate_supervisor.sh
sh tests/validate_action.sh
echo 'REPO VALIDATION PASSED'
