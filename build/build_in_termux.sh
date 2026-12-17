#!/data/data/com.termux/files/usr/bin/sh
set -eu
HERE=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
command -v d8 >/dev/null 2>&1 || { echo 'ERROR: d8 missing. Run: pkg install d8 zip'; exit 1; }
command -v zip >/dev/null 2>&1 || { echo 'ERROR: zip missing. Run: pkg install zip'; exit 1; }

JAVA_SRC=""
if [ -s "$HERE/../current/source/EventGuard.java" ]; then
  JAVA_SRC="$HERE/../current/source/EventGuard.java"
elif [ -s "$HERE/EventGuard.java" ]; then
  JAVA_SRC="$HERE/EventGuard.java"
fi

CLASSES_JAR="$HERE/EventGuard_v040_JavaClasses.jar"
if [ -n "$JAVA_SRC" ] && command -v javac >/dev/null 2>&1 && command -v jar >/dev/null 2>&1; then
  echo "Compiling $JAVA_SRC ..."
  rm -rf "$HERE/classes" "$CLASSES_JAR"
  mkdir -p "$HERE/classes"
  if ! javac --release 8 -d "$HERE/classes" "$JAVA_SRC" 2>/dev/null; then
    javac -source 8 -target 8 -d "$HERE/classes" "$JAVA_SRC"
  fi
  jar cf "$CLASSES_JAR" -C "$HERE/classes" .
elif [ -s "$HERE/EventGuard_v040_JavaClasses.jar" ]; then
  CLASSES_JAR="$HERE/EventGuard_v040_JavaClasses.jar"
  echo "Using existing $CLASSES_JAR"
else
  echo 'ERROR: javac/jar missing (pkg install openjdk-17) and EventGuard_v040_JavaClasses.jar not found.'
  exit 1
fi

rm -rf "$HERE/dex" "$HERE/guard.jar" "$HERE/guard.jar.sha256"
mkdir -p "$HERE/dex"
d8 --min-api 26 --output "$HERE/dex" "$CLASSES_JAR"
[ -s "$HERE/dex/classes.dex" ] || { echo 'ERROR: DEX not generated'; exit 1; }
(cd "$HERE/dex" && zip -q -0 "$HERE/guard.jar" classes*.dex)
[ -s "$HERE/guard.jar" ] || { echo 'ERROR: guard.jar missing'; exit 1; }

HASH=$(sha256sum "$HERE/guard.jar" | cut -d ' ' -f 1)
printf '%s\n' "$HASH" > "$HERE/guard.jar.sha256"
echo "DEX READY: $HERE/guard.jar"
echo "SHA-256:   $HASH"
echo 'Copy guard.jar and guard.jar.sha256 into current/ before zipping the module.'
