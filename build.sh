#!/bin/sh
# Builds ClaudeTouchBar.app and installs it to ~/Applications.
set -e
cd "$(dirname "$0")"
APP="build/ClaudeTouchBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -import-objc-header Sources/PrivateTouchBar.h Sources/main.swift -framework AppKit \
  -o "$APP/Contents/MacOS/ClaudeTouchBar"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp config.example.json "$APP/Contents/Resources/config.example.json"
# Sign with a local "ClaudeTouchBar Local" certificate (install.sh makes one) so macOS keeps the
# app's Accessibility permission across rebuilds. Falls back to ad-hoc signing without it.
IDENTITY=$(security find-identity -p codesigning 2>/dev/null | awk '/"ClaudeTouchBar Local"/ {print $2; exit}')
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" "$APP"
else
  echo "note: no ClaudeTouchBar Local certificate, signing ad-hoc (Accessibility resets on each build)"
  codesign --force --sign - "$APP"
fi
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/ClaudeTouchBar.app"
cp -R "$APP" "$HOME/Applications/"
echo "Installed $HOME/Applications/ClaudeTouchBar.app"
