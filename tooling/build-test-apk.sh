#!/usr/bin/env bash
# Build a debug APK (side-by-side test by default, or the main package with
# DSH_MAIN=1) and copy it where the phone can open it.
#
# On this phone the checkout is on a noexec FUSE mount and the toolchain is in
# /root; set DSH_BUILD_DIR to an ext4 copy (e.g. /root/build/dsh-Go). Only the
# source directories are synced, so local.properties, gradle.properties and the
# Gradle wrapper in the build copy stay intact.
#
#   bash tooling/build-test-apk.sh
#   DSH_BUILD_DIR=/root/build/dsh-Go DSH_OUT_DIR=/sdcard/Download/DSH-Go \
#     bash tooling/build-test-apk.sh
#
#   # Dart/asset-only iteration: no Gradle/Kotlin/NDK, much lower memory:
#   DSH_DART_ONLY=1 DSH_APK_NAME=... bash tooling/build-test-apk.sh
#
# Full builds use low-memory Gradle settings, stop Gradle/Kotlin daemons before
# and after, and abort if MemAvailable falls below DSH_MEMORY_ABORT_MB (default
# 1000) so a build cannot swap the phone into a freeze.
#
# The APK is meant to be tapped in the chat/file picker; optional command
# installation uses adb when DSH_INSTALL=1 and adb is on PATH. No file-manager
# UI automation is involved.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
APP="$REPO/app"
BUILD_APP="${DSH_BUILD_DIR:+$DSH_BUILD_DIR/app}"
BUILD_APP=${BUILD_APP:-$APP}
OUT_DIR=${DSH_OUT_DIR:-/sdcard/Download/DSH-Go}
VERSION=$(sed -n 's/^version: *//p' "$APP/pubspec.yaml" | head -n1 | cut -d+ -f1)
MAIN_BUILD=${DSH_MAIN:-0}
FORK_BUILD=${DSH_FORK_BUILD:-1}
BUILD_DEFINES=()
[[ "$FORK_BUILD" == 1 ]] && BUILD_DEFINES+=(--dart-define=DSH_FORK_BUILD=true)
DEFAULT_APK_NAME=dsh-go-${VERSION:-test}-$([[ "$MAIN_BUILD" == 1 ]] && echo main || echo test)-arm64.apk
APK_NAME=${DSH_APK_NAME:-$DEFAULT_APK_NAME}

if [[ "$BUILD_APP" != "$APP" ]]; then
  mkdir -p "$BUILD_APP"
  for rel in lib test assets android/app/src; do
    mkdir -p "$BUILD_APP/$rel"
    # Preserve mtimes so Gradle only rebuilds what actually changed; do not
    # delete the destination (a noexec checkout may lack rsync, and generated
    # build files live next to the source).
    cp -a "$APP/$rel/." "$BUILD_APP/$rel/"
  done
  for rel in pubspec.yaml pubspec.lock l10n.yaml; do
    [[ -f "$APP/$rel" ]] && cp -a "$APP/$rel" "$BUILD_APP/$rel"
  done
fi

export PATH="${DSH_FLUTTER_BIN:-/root/dev/flutter/bin}:${DSH_DART_BIN:-/root/dev/dart-sdk/bin}:$PATH"
export FLUTTER_ROOT=${FLUTTER_ROOT:-/root/dev/flutter}
export ANDROID_HOME=${ANDROID_HOME:-/root/android-sdk}
export ANDROID_SDK_ROOT=${ANDROID_SDK_ROOT:-$ANDROID_HOME}
export QEMU_LD_PREFIX=${QEMU_LD_PREFIX:-/root/x64root}
export PUB_HOSTED_URL=${PUB_HOSTED_URL:-https://pub.flutter-io.cn}
export JAVA_HOME=${JAVA_HOME:-$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")}
if [[ "$MAIN_BUILD" == 1 ]]; then
  export DSH_SIDE_BUILD=0
else
  export DSH_SIDE_BUILD=1
fi

AAPT2="$ANDROID_HOME/build-tools/36.0.0/aapt2"
APKSIGNER="$ANDROID_HOME/build-tools/36.0.0/apksigner"
if [[ -z "${DSH_ZIPALIGN:-}" ]]; then
  if [[ -x /root/bin/zipalign ]]; then DSH_ZIPALIGN=/root/bin/zipalign
  else DSH_ZIPALIGN="$ANDROID_HOME/build-tools/36.0.0/zipalign"; fi
fi

# A build that exhausts RAM makes Android swap and freeze the whole UI. Keep
# the build in its own session and abort before the device runs out of memory.
run_guarded() {
  local log=$1; shift
  local low=${DSH_MEMORY_ABORT_MB:-1000}
  local min=999999
  if command -v setsid >/dev/null 2>&1; then
    setsid nice -n 10 ionice -c 2 -n 7 "$@" >"$log" 2>&1 &
  else
    nice -n 10 "$@" >"$log" 2>&1 &
  fi
  local pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    local avail
    avail=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 999999)
    (( avail < min )) && min=$avail
    if (( avail < low )); then
      echo "== aborting build: available memory ${avail}MB < ${low}MB" >&2
      kill -TERM -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
      sleep 2
      kill -KILL -"$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      echo "== last build log lines:" >&2
      tail -20 "$log" >&2 || true
      return 124
    fi
    sleep 2
  done
  local code=0
  wait "$pid" || code=$?
  echo "== build log: $log (min available ${min}MB)" >&2
  return $code
}

stop_daemons() {
  if [[ -x "$BUILD_APP/android/gradlew" ]]; then
    (cd "$BUILD_APP/android" && timeout 60 ./gradlew --stop >/dev/null 2>&1 || true)
  fi
  # Flutter can leave a single-use Gradle daemon (and Kotlin daemon) behind
  # even with org.gradle.daemon=false; after a build they hold ~2 GB each and
  # make the next build swap the phone to death.
  pkill -f 'org.gradle.launcher.daemon.bootstrap.GradleDaemon' 2>/dev/null || true
  pkill -f 'org.jetbrains.kotlin.daemon.KotlinCompileDaemon' 2>/dev/null || true
}

source_hash() {
  (cd "$BUILD_APP" && find android/app/src -type f ! -name GeneratedPluginRegistrant.java -print0 2>/dev/null |
    sort -z | xargs -0 sha256sum 2>/dev/null | sha256sum | cut -d' ' -f1)
}

if [[ "${DSH_LOW_MEMORY:-1}" == 1 && -f "$BUILD_APP/android/gradle.properties" ]]; then
  python3 - "$BUILD_APP/android/gradle.properties" <<'PY'
import sys
path = sys.argv[1]
wanted = {
    "org.gradle.jvmargs": "-Xmx2048m -XX:MaxMetaspaceSize=512m -XX:ReservedCodeCacheSize=256m -XX:+HeapDumpOnOutOfMemoryError",
    "org.gradle.parallel": "false",
    "org.gradle.workers.max": "1",
    "org.gradle.daemon": "false",
    "kotlin.compiler.execution.strategy": "in-process",
}
lines = open(path, encoding="utf-8").read().splitlines()
seen = set()
out = []
for line in lines:
    key = line.split("=", 1)[0].strip()
    if key in wanted and not line.lstrip().startswith("#"):
        out.append(f"{key}={wanted[key]}")
        seen.add(key)
    else:
        out.append(line)
for key, value in wanted.items():
    if key not in seen:
        out.append(f"{key}={value}")
open(path, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
fi

cd "$BUILD_APP"
if [[ "${DSH_ANALYZE:-0}" == 1 ]]; then
  echo "== dart analyze"
  dart analyze
fi

PUB_HASH=$(cat pubspec.yaml pubspec.lock 2>/dev/null | sha256sum | cut -d' ' -f1)
if [[ "$(cat .dart_tool/dsh-pubspec.hash 2>/dev/null || true)" != "$PUB_HASH" ]]; then
  echo "== flutter pub get"
  flutter pub get --offline || flutter pub get
  mkdir -p .dart_tool
  echo "$PUB_HASH" > .dart_tool/dsh-pubspec.hash
fi

BASE_APK="$BUILD_APP/build/app/outputs/flutter-apk/app-arm64-debug.apk"
mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/$APK_NAME"

if [[ "${DSH_DART_ONLY:-0}" == 1 ]]; then
  # Dart/assets only: no Gradle, Kotlin, NDK or qemu-x86_64. The base APK's
  # native code stays; abort if Kotlin/native sources changed since it was built.
  stop_daemons
  if [[ -f "$BASE_APK.srchash" && "$(source_hash)" != "$(cat "$BASE_APK.srchash")" ]]; then
    echo "Kotlin/native sources changed since the base APK; run a full build first" >&2
    exit 2
  fi
  echo "== flutter build bundle (Dart-only; no Gradle/Kotlin)"
  run_guarded /tmp/dsh-bundle-build.log flutter build bundle --debug --target-platform android-arm64 --no-pub "${BUILD_DEFINES[@]}"
  python3 "$REPO/tooling/repack-debug-apk.py" \
    --base-apk "$BASE_APK" \
    --assets-dir "$BUILD_APP/build/flutter_assets" \
    --out "$OUT" \
    --apksigner "$APKSIGNER" \
    --zipalign "$DSH_ZIPALIGN"
  echo "== delivered (Dart-only; same versionCode/native code as base APK): $OUT"
  sha256sum "$OUT"
  if [[ -x "$AAPT2" ]]; then "$AAPT2" dump badging "$OUT" 2>/dev/null | head -n1 || true; fi
  exit 0
fi

echo "== flutter build apk (incremental)"
stop_daemons
run_guarded /tmp/dsh-apk-build.log flutter build apk --debug --flavor arm64 --target-platform android-arm64 --no-pub "${BUILD_DEFINES[@]}"
stop_daemons
cp -f "$BASE_APK" "$OUT"
source_hash > "$BASE_APK.srchash"
echo "== delivered: $OUT"
sha256sum "$OUT"
if [[ -x "$AAPT2" ]]; then "$AAPT2" dump badging "$OUT" 2>/dev/null | head -n1 || true; fi
if [[ "${DSH_INSTALL:-0}" == 1 ]]; then
  if command -v adb >/dev/null 2>&1; then
    adb install -r -d "$OUT"
  else
    echo "adb not on PATH; install by tapping $OUT in the chat/file picker" >&2
    exit 1
  fi
fi
