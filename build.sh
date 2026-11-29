#!/bin/bash
# Compila l'app universale (Intel + Apple Silicon), minimo macOS 10.15.
set -euo pipefail
rm -rf build dist && mkdir -p build dist
APP="build/Rimuovi Metadati Web.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target x86_64-apple-macos10.15 src/main.swift -o build/bin-x86_64
swiftc -O -target arm64-apple-macos11 src/main.swift -o build/bin-arm64
lipo -create build/bin-x86_64 build/bin-arm64 -output "$APP/Contents/MacOS/RimuoviMetadatiWeb"
cp Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
iconutil -c icns icon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
codesign --force --deep -s - "$APP"
codesign --verify --verbose "$APP"
lipo -info "$APP/Contents/MacOS/RimuoviMetadatiWeb"
otool -l build/bin-x86_64 | grep -A3 LC_BUILD_VERSION | head -4 || true
(cd build && ditto -c -k --sequesterRsrc --keepParent "Rimuovi Metadati Web.app" "../dist/Rimuovi Metadati Web.zip")
