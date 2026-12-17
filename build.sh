#!/bin/bash
# Builds build/Screencast.app (Apple Silicon). Usage: ./build.sh [--run]
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Screencast"

[ -f Resources/AppIcon.icns ] || swift Scripts/make-icon.swift "$PWD"

APP=build/Screencast.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Screencast"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Sign with a real identity if one exists (keeps Screen Recording permission across rebuilds);
# otherwise ad-hoc sign (macOS will ask for permission again after each rebuild).
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [ "${1:-}" = "--run" ]; then open "$APP"; fi
