#!/bin/sh
# Builds and starts the menu-bar remote: ~/Applications/TV Remote.app
set -e
cd "$(dirname "$0")"
app="$HOME/Applications/TV Remote.app"
pkill -x TVRemote || true
mkdir -p "$app/Contents/MacOS"
swiftc -O -parse-as-library TVRemote.swift -o "$app/Contents/MacOS/TVRemote"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.tvremote</string>
  <key>CFBundleName</key><string>TV Remote</string>
  <key>CFBundleExecutable</key><string>TVRemote</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Sends remote key presses to the TV on your Wi-Fi.</string>
</dict></plist>
EOF
codesign --force --sign - "$app"
open "$app"
