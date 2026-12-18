#!/bin/bash
# Builds the universal app (Intel + Apple Silicon), minimum macOS 10.15.
set -euo pipefail
rm -rf build dist && mkdir -p build dist
APP="build/PDF Image Export.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target x86_64-apple-macos10.15 src/main.swift -o build/bin-x86_64
swiftc -O -target arm64-apple-macos11 src/main.swift -o build/bin-arm64
lipo -create build/bin-x86_64 build/bin-arm64 -output "$APP/Contents/MacOS/PDFImageExport"
cp Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
iconutil -c icns icon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
codesign --force --deep -s - "$APP"
codesign --verify --verbose "$APP"
lipo -info "$APP/Contents/MacOS/PDFImageExport"
(cd build && ditto -c -k --sequesterRsrc --keepParent "PDF Image Export.app" "../dist/PDF Image Export.zip")
