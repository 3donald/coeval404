#!/bin/bash
# Builds COEVAL World for iPhone, checks it in the simulator, then makes an unsigned .ipa for Sideloadly.
set -uo pipefail
cd "$(dirname "$0")"
mkdir -p dist
exec > >(tee dist/build-log.txt) 2>&1
set -e
brew list xcodegen >/dev/null 2>&1 || brew install xcodegen
xcodegen generate
du -sh web

# device build, unsigned (Sideloadly signs it with your Apple ID)
xcodebuild -project CoevalWorld.xcodeproj -scheme CoevalWorld -configuration Release -sdk iphoneos \
  -derivedDataPath build/dev CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" -quiet build
rm -rf build/Payload && mkdir -p build/Payload
cp -R build/dev/Build/Products/Release-iphoneos/CoevalWorld.app build/Payload/
ls build/Payload/CoevalWorld.app | head -20
test -f build/Payload/CoevalWorld.app/web/index.html
(cd build && zip -qry ../dist/COEVAL-World.ipa Payload)
ls -la dist

# simulator check (never blocks the delivery of the .ipa)
set +e
SIM=$(xcrun simctl list devices available -j | python3 -c '
import json,sys
d=json.load(sys.stdin)["devices"]
c=[(k,x) for k,v in d.items() if "iOS" in k for x in v if x["name"].startswith("iPhone")]
c.sort(key=lambda t:(t[0], "Pro Max" in t[1]["name"], t[1]["name"]))
print(c[-1][1]["udid"])')
echo "Simulator: $SIM"
xcodebuild -project CoevalWorld.xcodeproj -scheme CoevalWorld -configuration Debug -sdk iphonesimulator \
  -destination "id=$SIM" -derivedDataPath build/sim -quiet build
xcrun simctl boot "$SIM" || true
xcrun simctl bootstatus "$SIM" -b
xcrun simctl install "$SIM" build/sim/Build/Products/Debug-iphonesimulator/CoevalWorld.app
ID=com.donaldgjoka.coevalworld
xcrun simctl launch "$SIM" $ID -autoenter
prev=0
for t in 20 60 120 200; do
  sleep $((t - prev)); prev=$t
  xcrun simctl io "$SIM" screenshot "dist/screenshot-$t.png"
  xcrun simctl spawn "$SIM" launchctl list | grep -q coevalworld || echo "!! at ${t}s the app is not running"
done
DATA=$(xcrun simctl get_app_container "$SIM" $ID data)
echo "== page log"; cat "$DATA/Documents/log.txt"
find ~/Library/Logs/DiagnosticReports -iname "*CoevalWorld*" -mmin -60 2>/dev/null | while read f; do echo "== $f"; head -c 4000 "$f"; done
ls -la dist
exit 0
