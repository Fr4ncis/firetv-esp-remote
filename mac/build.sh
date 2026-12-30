#!/bin/sh
# Builds mac/build/Fire TV ESP Remote.app (needs the Xcode command line tools and PlatformIO).
set -e
VERSION=0.2.2  # raise before mac/release.sh
cd "$(dirname "$0")"
APP="build/Fire TV ESP Remote.app"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -parse-as-library Remote.swift Update.swift -o "$APP/Contents/MacOS/FireTVRemote"
# icon.png (1024 px, transparent corners) becomes the app's icon
mkdir -p "$APP/Contents/Resources" build/icon.iconset
for n in 16 32 128 256 512; do
  sips -z $n $n icon.png --out build/icon.iconset/icon_${n}x${n}.png >/dev/null
  sips -z $((n * 2)) $((n * 2)) icon.png --out build/icon.iconset/icon_${n}x${n}@2x.png >/dev/null
done
iconutil -c icns build/icon.iconset -o "$APP/Contents/Resources/icon.icns"
# The firmware, in two pieces that skip the pairings stored at 0x9000 to 0xDFFF
pio run -s -d ..
FW=../.pio/build/esp32s3
BOOT_APP0="${PLATFORMIO_CORE_DIR:-$HOME/.platformio}/packages/framework-arduinoespressif32/tools/partitions/boot_app0.bin"
python3 - "$FW" "$BOOT_APP0" "$APP/Contents/Resources" <<'EOF'
import sys
fw, boot_app0, out = sys.argv[1:]
read = lambda path: open(path, "rb").read()
boot, table, select = read(fw + "/bootloader.bin"), read(fw + "/partitions.bin"), read(boot_app0)
assert len(boot) <= 0x8000 and len(table) <= 0x1000 and len(select) == 0x2000
open(out + "/boot.bin", "wb").write(boot.ljust(0x8000, b"\xff") + table)  # at 0x0
open(out + "/app.bin", "wb").write(select + read(fw + "/firmware.bin"))  # at 0xe000
EOF
# espflash, which writes it; shortcut: Apple silicon only, add the x86_64 build and lipo to support Intel Macs
V=4.7.0
SHA=4313a4cf3e05036d4e1d8edeef938a11661eb5b9ba5759cabbf48ad4f6fbc180
ZIP=build/espflash-$V.zip
[ -f $ZIP ] || curl -fsSL -o $ZIP https://github.com/esp-rs/espflash/releases/download/v$V/espflash-aarch64-apple-darwin.zip
echo "$SHA  $ZIP" | shasum -a 256 -c - >/dev/null || { rm -f $ZIP; echo "espflash download is corrupt" >&2; exit 1; }
unzip -qo $ZIP espflash -d "$APP/Contents/Resources"
# macOS shows Credits.rtf in the About window
cp Credits.rtf "$APP/Contents/Resources"
rm -rf "$APP/Contents/Resources/licenses" "$APP/Contents/Resources/espflash-LICENSE.txt"
cp -R licenses "$APP/Contents/Resources"
cp ../LICENSE "$APP/Contents/Resources/licenses/Fire-TV-ESP-Remote-MIT.txt"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Fire TV ESP Remote</string>
  <key>CFBundleIdentifier</key><string>net.fr4ncis.firetv-esp-remote</string>
  <key>CFBundleExecutable</key><string>FireTVRemote</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>NSHumanReadableCopyright</key><string>© 2026 Francesco Mattia</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
codesign --force --sign - "$APP"
echo "$APP"
