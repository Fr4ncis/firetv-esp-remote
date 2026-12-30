#!/bin/sh
# Builds mac/build/Fire TV Remote.app (needs the Xcode command line tools).
set -e
cd "$(dirname "$0")"
APP="build/Fire TV Remote.app"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -parse-as-library Remote.swift -o "$APP/Contents/MacOS/FireTVRemote"
# icon.png (1024 px, transparent corners) becomes the app's icon
mkdir -p "$APP/Contents/Resources" build/icon.iconset
for n in 16 32 128 256 512; do
  sips -z $n $n icon.png --out build/icon.iconset/icon_${n}x${n}.png >/dev/null
  sips -z $((n * 2)) $((n * 2)) icon.png --out build/icon.iconset/icon_${n}x${n}@2x.png >/dev/null
done
iconutil -c icns build/icon.iconset -o "$APP/Contents/Resources/icon.icns"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Fire TV Remote</string>
  <key>CFBundleIdentifier</key><string>net.fr4ncis.firetv-esp-remote</string>
  <key>CFBundleExecutable</key><string>FireTVRemote</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
echo "$APP"
