#!/bin/bash
# Builds and tests Clean3000 Mail, then makes an unsigned .ipa for Sideloadly.
set -euo pipefail
cd "$(dirname "$0")"
brew list xcodegen >/dev/null 2>&1 || brew install xcodegen
xcodegen generate
mkdir -p dist

SIM=$(xcrun simctl list devices available -j | python3 -c '
import json,sys
d=json.load(sys.stdin)["devices"]
c=[(k,x) for k,v in d.items() if "iOS" in k for x in v if x["name"].startswith("iPhone")]
c.sort(key=lambda t:(t[0], "Pro Max" in t[1]["name"], t[1]["name"]))
print(c[-1][1]["udid"])')
echo "Simulator: $SIM"

# unit tests
xcodebuild test -project Clean3000Mail.xcodeproj -scheme Clean3000Mail -destination "id=$SIM" -quiet

# simulator build and screenshots (demo data)
xcodebuild -project Clean3000Mail.xcodeproj -scheme Clean3000Mail -configuration Debug -sdk iphonesimulator \
  -destination "id=$SIM" -derivedDataPath build/sim -quiet build
xcrun simctl boot "$SIM" || true
xcrun simctl bootstatus "$SIM" -b
xcrun simctl install "$SIM" build/sim/Build/Products/Debug-iphonesimulator/Clean3000Mail.app
shot() { # name, launch args...
  local name=$1; shift
  xcrun simctl terminate "$SIM" com.donaldgjoka.clean3000mail 2>/dev/null || true
  xcrun simctl launch "$SIM" com.donaldgjoka.clean3000mail -demo "$@"
  sleep 10
  xcrun simctl io "$SIM" screenshot "dist/$name.png"
  if ! xcrun simctl spawn "$SIM" launchctl list | grep -q clean3000mail; then
    echo "!! $name: app is not running (crash?)"
    xcrun simctl spawn "$SIM" log show --last 40s --style compact --predicate 'process == "Clean3000Mail"' | tail -40 || true
  fi
}
shot screenshot-attachments
shot screenshot-storage -tab 1
shot screenshot-videos -tab 1 -screen videos
shot screenshot-duplicates -tab 1 -screen duplicates
shot screenshot-shots -tab 1 -screen shots
shot screenshot-guide -tab 1 -screen guide
shot screenshot-folders -tab 1 -screen folders
shot screenshot-folder-files -tab 1 -screen folder:chrome
shot screenshot-accounts -tab 2

# device build, unsigned (Sideloadly signs it with your Apple ID)
xcodebuild -project Clean3000Mail.xcodeproj -scheme Clean3000Mail -configuration Release -sdk iphoneos \
  -derivedDataPath build/dev CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" -quiet build
rm -rf build/Payload && mkdir -p build/Payload
cp -R build/dev/Build/Products/Release-iphoneos/Clean3000Mail.app build/Payload/
(cd build && zip -qry ../dist/Clean3000-Mail.ipa Payload)
find ~/Library/Logs/DiagnosticReports -iname "*Clean3000*" -mmin -60 2>/dev/null | while read f; do echo "== $f"; head -c 6000 "$f"; done
ls -la dist
