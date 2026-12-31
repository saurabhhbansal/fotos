#!/bin/bash
# check-move-apps.sh <booted simulator> – two real apps, one with the old and one with the new ID: does everything get from one to the other?
# In the root folder, needs XcodeGen. (The file itself: scripts/check-move.swift)
set -euo pipefail
udid=$1 old=org.homeroll.drime new=dev.saurabhbansal.fotos file=/tmp/fotos-move-test
xcodegen generate -q
for id in $old $new; do
  xcodebuild -project Fotos.xcodeproj -scheme Fotos -configuration Debug -destination "generic/platform=iOS Simulator" -derivedDataPath build-move \
    ARCHS=arm64 CODE_SIGNING_ALLOWED=NO FOTOS_ID=$id build >"build-move-$id.log" 2>&1 || { grep -E "error:" "build-move-$id.log" | sort -u | head -40; exit 1; }
  app=$(ls -d build-move/Build/Products/*/Fotos.app)
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")" = $id ]
  xcrun simctl install "$udid" "$app"
  xcrun simctl privacy "$udid" grant photos $id
done
step() {   # <app> <what> – starts it and waits for its answer
  rm -f $file.done
  xcrun simctl terminate "$udid" "$1" 2>/dev/null || true
  SIMCTL_CHILD_HR_MOVE=$2 SIMCTL_CHILD_HR_MOVE_FILE=$file xcrun simctl launch "$udid" "$1" >/dev/null
  for _ in $(seq 120); do [ ! -f $file.done ] || break; sleep 1; done
  cat $file.done; echo
}
rm -f $file
out=$(step $old out); echo "old app: $out"
device=${out%% *}
[[ "$out" == *"resting true" ]] || exit 1
[ "$(step $new in | tee /dev/stderr)" = ok ] || exit 1
now=$(step $new look); echo "new app: $now"
[ "$now" = "$device arrived true caption At the lake cloud 1 ada true days 17" ] || { echo "NOT OK"; exit 1; }
xcrun simctl terminate "$udid" $old || true; xcrun simctl launch "$udid" $old >/dev/null; sleep 4; xcrun simctl io "$udid" screenshot /tmp/move-old.png
xcrun simctl terminate "$udid" $new || true; xcrun simctl launch "$udid" $new >/dev/null; sleep 6; xcrun simctl io "$udid" screenshot /tmp/move-new.png
echo "move between two apps: ok"
