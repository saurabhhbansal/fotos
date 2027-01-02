#!/bin/bash
# check-move-apps.sh <booted simulator> – two real apps, one with the old and one with the new ID: does everything get from one to the other?
# First only the data, then the way through the screens (UITests/MoveTests.swift). In the root folder, needs XcodeGen.
# Pictures and logs: /tmp/move-*. (The file itself: scripts/check-move.swift)
set -euo pipefail
udid=$1 old=org.homeroll.drime new=dev.saurabhbansal.fotos out=/tmp/move-new-app
xcodegen generate -q
build() {   # <ID> <build|build-for-testing>
  xcodebuild -project Fotos.xcodeproj -scheme Fotos -configuration Debug -destination "generic/platform=iOS Simulator" -derivedDataPath build-move \
    ARCHS=arm64 CODE_SIGNING_ALLOWED=NO FOTOS_ID=$1 "$2" >"/tmp/move-build-$1.log" 2>&1 || { grep -E "error:" "/tmp/move-build-$1.log" | sort -u | head -40; exit 1; }
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$(ls -d build-move/Build/Products/*/Fotos.app)/Info.plist")" = "$1" ]
}
build $new build
rm -rf $out && mkdir $out && cp -R build-move/Build/Products/*/Fotos.app $out/
build $old build-for-testing      # the tests belong to this one
app=$(ls -d build-move/Build/Products/*/Fotos.app) run=$(ls build-move/Build/Products/*.xctestrun)
# a few photos: the import looks whether it is the same library
for i in $(seq 6); do
  sips -s format jpeg -Z $((400 + i * 20)) Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png --out /tmp/move-photo-$i.jpg >/dev/null
done
xcrun simctl addmedia "$udid" /tmp/move-photo-*.jpg

result=0
for t in testData testScreens; do
  # both as on the first day, for Photos too
  for id in $old $new; do xcrun simctl uninstall "$udid" $id || true; xcrun simctl privacy "$udid" reset photos $id || true; done
  xcrun simctl install "$udid" "$app"; xcrun simctl install "$udid" $out/Fotos.app
  if xcodebuild test-without-building -xctestrun "$run" -destination "platform=iOS Simulator,id=$udid" -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 600 -only-testing:FotosUITests/MoveTests/$t >/tmp/move-$t.log 2>&1; then echo "$t: ok"; else echo "$t: NOT OK"; result=1; fi
  grep -E "^MOVE|error:" /tmp/move-$t.log || true
done
if [ $result != 0 ]; then
  xcrun simctl spawn "$udid" log show --last 15m --style compact --predicate 'subsystem == "org.homeroll.drime" OR process == "Fotos" OR process CONTAINS[c] "sharing" OR (process == "SpringBoard" AND eventMessage CONTAINS "dev.saurabhbansal.fotos")' >/tmp/move-app.log || true
  for f in ~/Library/Logs/DiagnosticReports/*Fotos*; do [ ! -f "$f" ] || cp "$f" /tmp/move-crash-"$(basename "$f")"; done
  exit 1
fi
echo "move between two apps: ok"
