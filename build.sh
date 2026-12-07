#!/bin/bash
# Builds "Mute Video.app" in this folder. Needs Apple's Command Line Tools (xcode-select --install).
set -e
cd "$(dirname "$0")"
APP="Mute Video.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library -suppress-warnings -target "$(uname -m)-apple-macos13.0" \
  source/App.swift -o "$APP/Contents/MacOS/MuteVideo"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"
