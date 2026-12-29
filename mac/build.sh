#!/bin/sh
# Builds mac/build/Fire TV Remote.app (needs the Xcode command line tools).
set -e
cd "$(dirname "$0")"
APP="build/Fire TV Remote.app"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -parse-as-library Remote.swift -o "$APP/Contents/MacOS/FireTVRemote"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Fire TV Remote</string>
  <key>CFBundleIdentifier</key><string>net.fr4ncis.firetv-esp-remote</string>
  <key>CFBundleExecutable</key><string>FireTVRemote</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
echo "$APP"
