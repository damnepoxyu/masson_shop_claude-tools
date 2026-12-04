#!/bin/bash
# Builds "Claude Backup.app" (universal: Apple Silicon + Intel, macOS 13+).
# Needs Xcode command line tools. Usage: build.sh [output folder]
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$HERE/build}"
APP="$OUT/Claude Backup.app"
mkdir -p "$OUT"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for arch in arm64 x86_64; do
  swiftc -O -parse-as-library -target "$arch-apple-macos13.0" "$HERE/app/ClaudeBackup.swift" -o "$OUT/ClaudeBackup-$arch"
done
lipo -create -output "$APP/Contents/MacOS/ClaudeBackup" "$OUT/ClaudeBackup-arm64" "$OUT/ClaudeBackup-x86_64"
rm -f "$OUT/ClaudeBackup-arm64" "$OUT/ClaudeBackup-x86_64"
cp "$HERE/app/Info.plist" "$APP/Contents/Info.plist"
cp "$HERE/Resources/claude-backup.sh" "$HERE/Resources/sanitize.js" "$HERE/Resources/AppIcon.icns" "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/claude-backup.sh" "$APP/Contents/MacOS/ClaudeBackup"
codesign --force --deep --sign - "$APP"
lipo -info "$APP/Contents/MacOS/ClaudeBackup"
echo "$APP"
