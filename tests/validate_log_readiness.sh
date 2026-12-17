#!/bin/sh
# Exercise the real logsink against a fresh host directory, never an Android device.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' 0
sed -e 's|^DATA=/data/adb/eventguard_v03$|DATA=$TEST_DATA|' \
    -e 's|/system/bin/||g' "$ROOT/current/bin/logsink.sh" > "$TMP/logsink.sh"

emit() {
  printf '2026-12-17 10:11:12.000 %s\n' "$1" | TEST_DATA="$TMP" sh "$TMP/logsink.sh"
}

emit 'WARNING INITIAL_PASS_FAILED checked=2 failed=1'
test -s "$TMP/heartbeat" && test ! -e "$TMP/ready"
emit 'FALLBACK_COMPLETE checked=2 failed=1'
test ! -e "$TMP/ready"
emit 'READY mode=restore backend=shell'
test -f "$TMP/ready"
emit 'WARNING HEALTH_CHECK_FAILED packages=1'
test ! -e "$TMP/ready"
emit 'ERROR READ this text is not an event: READY mode=restore'
test ! -e "$TMP/ready"
emit 'HEALTH_CHECK_OK packages=3'
test -f "$TMP/ready"
emit 'FATAL BINDER_DIED appops_service_lost'
test ! -e "$TMP/ready"
printf '%s\n' 'LOG_READINESS_TEST_OK'
