#!/bin/sh
# JVM smoke & negative validation tests for compiled EventGuard classes (no Android needed).
set -eu

CLASSES_DIR="${1:-dist/classes}"
if [ ! -d "$CLASSES_DIR" ]; then
  echo "ERROR: classes directory not found: $CLASSES_DIR" >&2
  exit 1
fi

TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST"' 0
MAIN_CLASS="local.appopsprobe.EventGuard"

pass() { printf '[OK] %s\n' "$1"; }
die()  { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

run_case() {
  EXP_RC=$1
  EXP_TEXT=$2
  LABEL=$3
  shift 3
  OUT_FILE="$TMPDIR_TEST/out.txt"
  set +e
  java -cp "$CLASSES_DIR" "$MAIN_CLASS" "$@" >"$OUT_FILE" 2>&1
  RC=$?
  set -e
  if [ "$RC" -ne "$EXP_RC" ]; then
    cat "$OUT_FILE" >&2
    die "$LABEL: expected rc=$EXP_RC, got rc=$RC"
  fi
  if ! grep -Fq "$EXP_TEXT" "$OUT_FILE"; then
    cat "$OUT_FILE" >&2
    die "$LABEL: output missing '$EXP_TEXT'"
  fi
  pass "$LABEL (rc=$RC)"
}

# 1. Built-in unit self-test
run_case 0 'SELFTEST_OK' 'selftest' --selftest
run_case 0 'PACKAGE_WATCH_TEST_OK' 'real filesystem package event' --test-package-watch

# 2. --dump-api handles missing Android classes gracefully on standard JVM
run_case 0 'WARN BUILD_VERSION' 'dump-api graceful on JVM' --dump-api

# 3. CLI usage checks
run_case 2 'EventGuard ' 'no-args usage exit 2'
run_case 2 'EventGuard ' 'invalid mode exit 2' bogus a b

# Prepare base valid configs
printf 'com.example.bank\n' > "$TMPDIR_TEST/ok_pkg.txt"
cat > "$TMPDIR_TEST/ok_settings.properties" <<'EOF'
fallback_minutes=10
max_retries=3
backend=auto
android_user=0
autostart=false
action_mode=apply
log_path=none
log_max_kb=64
EOF

# 4. Negative package tests
printf '# only comments\n\n' > "$TMPDIR_TEST/empty_pkg.txt"
run_case 1 'packages list is empty' 'reject empty packages.txt' probe "$TMPDIR_TEST/empty_pkg.txt" "$TMPDIR_TEST/ok_settings.properties"

printf 'not_a_package\n' > "$TMPDIR_TEST/bad_pkg.txt"
run_case 1 'bad package' 'reject invalid package name' probe "$TMPDIR_TEST/bad_pkg.txt" "$TMPDIR_TEST/ok_settings.properties"

: > "$TMPDIR_TEST/101_pkg.txt"
I=1
while [ "$I" -le 101 ]; do
  printf 'com.example.app%d\n' "$I" >> "$TMPDIR_TEST/101_pkg.txt"
  I=$((I + 1))
done
run_case 1 'max 100 packages' 'reject 101 unique packages' probe "$TMPDIR_TEST/101_pkg.txt" "$TMPDIR_TEST/ok_settings.properties"

# 5. Deduplication accepts 200 lines representing 100 unique packages and reaches Android connect()
: > "$TMPDIR_TEST/dup100_pkg.txt"
I=1
while [ "$I" -le 100 ]; do
  printf 'com.example.app%d\n' "$I" >> "$TMPDIR_TEST/dup100_pkg.txt"
  printf 'com.example.app%d\n' "$I" >> "$TMPDIR_TEST/dup100_pkg.txt"
  I=$((I + 1))
done
run_case 1 'packages=100' 'dedup 200 lines -> 100 unique packages' probe "$TMPDIR_TEST/dup100_pkg.txt" "$TMPDIR_TEST/ok_settings.properties"

# 6. Negative settings tests
printf 'fallback_minutes=0\n' > "$TMPDIR_TEST/bad_fb.properties"
run_case 1 'fallback_minutes' 'reject fallback_minutes=0' probe "$TMPDIR_TEST/ok_pkg.txt" "$TMPDIR_TEST/bad_fb.properties"

printf 'backend=magisk\n' > "$TMPDIR_TEST/bad_backend.properties"
run_case 1 'invalid backend' 'reject invalid backend' probe "$TMPDIR_TEST/ok_pkg.txt" "$TMPDIR_TEST/bad_backend.properties"

printf 'android_user=100\n' > "$TMPDIR_TEST/bad_user.properties"
run_case 1 'android_user' 'reject android_user=100' probe "$TMPDIR_TEST/ok_pkg.txt" "$TMPDIR_TEST/bad_user.properties"

printf 'log_max_kb=8\n' > "$TMPDIR_TEST/bad_kb.properties"
run_case 1 'log_max_kb' 'reject log_max_kb=8' probe "$TMPDIR_TEST/ok_pkg.txt" "$TMPDIR_TEST/bad_kb.properties"

run_case 0 'CONFIG_OK packages=1 user=0' 'config-only validation without Binder' validate "$TMPDIR_TEST/ok_pkg.txt" "$TMPDIR_TEST/ok_settings.properties"
# 7. Real repository configs pass validation and stop only at missing Android IBinder
run_case 1 'android.os.IBinder' 'repo configs reach Binder connect()' probe current/config/packages.txt current/config/settings.properties

echo 'ALL JAVA CLI TESTS PASSED'
