#!/bin/bash
# Builds "Video Stills.app" for Intel Macs, macOS 11 Big Sur and later.
# python.org Python 3.12 (built for macOS 11+); interface in the Mac's WebKit via pywebview.
set -euo pipefail
PY=/Library/Frameworks/Python.framework/Versions/3.12/bin/python3
rm -rf build dist venv && mkdir -p build dist
"$PY" -m venv venv
source venv/bin/activate
pip install --quiet --upgrade pip
pip install --quiet pyinstaller==6.11.1 pywebview==5.3.2 imageio-ffmpeg==0.5.1 certifi

mkdir -p build/icon.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s icon-1024.png --out build/icon.iconset/icon_${s}x${s}.png >/dev/null
  d=$((s*2))
  sips -z $d $d icon-1024.png --out build/icon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/icon.iconset -o build/AppIcon.icns

export MACOSX_DEPLOYMENT_TARGET=11.0
pyinstaller --noconfirm --clean --windowed \
  --name "Video Stills" \
  --icon "$PWD/build/AppIcon.icns" \
  --osx-bundle-identifier com.coeval.videostills \
  --collect-all webview \
  --collect-all imageio_ffmpeg \
  --collect-data certifi \
  --add-data "$PWD/src/ui:ui" \
  --distpath build/app --workpath build/work --specpath build \
  "$PWD/src/video-stills.py"

APP="build/app/Video Stills.app"
PL="$APP/Contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string "11.0" "$PL"
plutil -replace NSHighResolutionCapable -bool true "$PL"
plutil -replace CFBundleShortVersionString -string "2.0" "$PL"
plutil -replace CFBundleVersion -string "2" "$PL"
# local web server on 127.0.0.1 for the interface and the video preview
plutil -replace NSAppTransportSecurity -xml "<dict><key>NSAllowsLocalNetworking</key><true/><key>NSAllowsArbitraryLoads</key><true/></dict>" "$PL"
codesign --force --deep -s - "$APP"
codesign --verify --verbose "$APP"
(cd build/app && ditto -c -k --sequesterRsrc --keepParent "Video Stills.app" "../../dist/Video Stills.zip")
ls -lh dist
