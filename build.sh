#!/bin/bash
# Builds Clean3000.app for Intel Macs, compatible with macOS 11 Big Sur and newer.
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=11.0
PYVER=3.13.9
PY=/Library/Frameworks/Python.framework/Versions/3.13/bin/python3

if [ ! -x "$PY" ]; then
  curl -fsSLo /tmp/python.pkg "https://www.python.org/ftp/python/$PYVER/python-$PYVER-macos11.pkg"
  sudo installer -pkg /tmp/python.pkg -target /
fi
"$PY" -m venv build/venv
. build/venv/bin/activate
python -m pip install --quiet --upgrade pip
python -m pip install --quiet --only-binary cryptography,cffi,psutil,pillow,qh3,pyobjc-core -r requirements.txt
python -m pip list 2>/dev/null | grep -i -E "cryptography|pymobiledevice3|pywebview|pyinstaller"

# icon
rm -rf build/Clean3000.iconset && mkdir -p build/Clean3000.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s icon.png --out build/Clean3000.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) icon.png --out build/Clean3000.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/Clean3000.iconset -o build/Clean3000.icns

rm -rf dist
pyinstaller --noconfirm --clean --windowed --name Clean3000 \
  --icon build/Clean3000.icns \
  --osx-bundle-identifier com.donaldgjoka.clean3000 \
  --target-arch x86_64 \
  --add-data "index.html:." \
  --hidden-import pymobiledevice3.usbmux \
  --hidden-import pymobiledevice3.lockdown \
  --hidden-import pymobiledevice3.services.installation_proxy \
  --hidden-import pymobiledevice3.services.afc \
  --collect-submodules webview \
  --collect-data certifi \
  --exclude-module IPython --exclude-module xonsh --exclude-module fastapi --exclude-module uvicorn \
  --exclude-module google --exclude-module usb --exclude-module sslpsk_pmd3 --exclude-module pytun_pmd3 \
  --exclude-module tkinter --exclude-module pytest --exclude-module pymobiledevice3.cli \
  --exclude-module pymobiledevice3.remote --exclude-module pymobiledevice3.tunneld \
  --exclude-module pymobiledevice3.restore --exclude-module pymobiledevice3.irecv \
  clean3000_app.py

APP=dist/Clean3000.app
# drop optional native libraries Clean3000 never loads (USB recovery mode, tunnels)
find "$APP" \( -name 'libusb*.dylib' -o -name 'ossl-modules' \) -prune -print -exec rm -rf {} + || true
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 1.0" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 11.0" "$APP/Contents/Info.plist" 2>/dev/null || \
  /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 11.0" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :NSAppleEventsUsageDescription string 'Clean3000 asks macOS for your admin password to clean system caches.'" "$APP/Contents/Info.plist" 2>/dev/null || true

# every binary must run on macOS 11
python check_minos.py "$APP" 11.0

codesign --force --deep -s - "$APP"
"$APP/Contents/MacOS/Clean3000" --selftest

ditto -c -k --keepParent "$APP" dist/Clean3000.zip
ls -la dist
