#!/usr/bin/env bash
# Print the identity an installed test APK should show in About, plus its hash
# and signature status. Keeps acceptance checks to one command.
set -euo pipefail

APK=${1:?usage: tooling/test-apk-info.sh <apk>}
ANDROID_HOME=${ANDROID_HOME:-/root/android-sdk}
BUILD_TOOLS="$ANDROID_HOME/build-tools/36.0.0"
AAPT2="$BUILD_TOOLS/aapt2"
APKSIGNER="$BUILD_TOOLS/apksigner"
[[ -f "$APK" ]] || { echo "APK not found: $APK" >&2; exit 1; }

BADGING=$("$AAPT2" dump badging "$APK" 2>/dev/null)
BADGING=${BADGING%%$'\n'*}
NAME=$(sed -n "s/.*package: name='\([^']*\)'.*/\1/p" <<<"$BADGING")
VERSION_NAME=$(sed -n "s/.*versionName='\([^']*\)'.*/\1/p" <<<"$BADGING")
VERSION_CODE=$(sed -n "s/.*versionCode='\([^']*\)'.*/\1/p" <<<"$BADGING")

echo "apk: $APK"
echo "package: $NAME"
echo "expected device version: $VERSION_NAME ($VERSION_CODE)"
echo "sha256: $(sha256sum "$APK" | cut -d' ' -f1)"
if "$APKSIGNER" verify "$APK" >/dev/null 2>&1; then
  echo "signature: OK"
else
  echo "signature: FAILED" >&2
  exit 1
fi
