#!/bin/bash
# store-build.sh check|upload – the build for TestFlight and the App Store. docs/app-store/upload.md says what it needs and how to start it on GitHub.
#   check    archives it without any key and looks into it
#   upload   the same, then Apple signs it (certificate and profiles are made and kept by Apple, "cloud signing") and it goes to App Store Connect
# For upload: TEAM_ID, ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY (the text of the .p8 file). UPLOAD: the number of this upload, higher each time.
# The archive itself is not signed by Xcode: that would make a new development certificate on every fresh Mac until Apple refuses more.
set -euo pipefail
cd "$(dirname "$0")/.."
what=${1:-check}
[[ "$what" = check || "$what" = upload ]] || { echo "store-build.sh check|upload" >&2; exit 2; }
if [ "$what" = upload ]; then
  for v in TEAM_ID ASC_KEY_ID ASC_ISSUER_ID ASC_KEY UPLOAD; do [ -n "${!v:-}" ] || { echo "$v is missing (docs/app-store/upload.md)" >&2; exit 2; }; done
fi

out="$PWD/build-store" archive="$PWD/build-store/Fotos.xcarchive"
rm -rf "$out"; mkdir -p "$out"
# "11.42": the version's own number, then the upload. App Store Connect takes each only once.
build="$(sed -nE 's/.*CURRENT_PROJECT_VERSION: "([0-9]+)".*/\1/p' project.yml).${UPLOAD:-0}"
xcodegen generate -q
if ! xcodebuild archive -project Fotos.xcodeproj -scheme Fotos -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$out/derived" -archivePath "$archive" FOTOS_STORE=APPSTORE CURRENT_PROJECT_VERSION="$build" DEVELOPMENT_TEAM="${TEAM_ID:-}" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  OTHER_SWIFT_FLAGS="-file-prefix-map $PWD=." OTHER_CFLAGS="-ffile-prefix-map=$PWD=." >"$out/build.log" 2>&1; then
  grep -E "error:" -A3 "$out/build.log" | head -60 || tail -40 "$out/build.log"
  exit 1
fi
app="$archive/Products/Applications/Fotos.app"
# The export takes the rights (the app group) from the signature that is there: this one says which, Apple's replaces it. Inner parts first.
codesign -f -s - --entitlements Widget/FotosWidget.entitlements "$app/PlugIns/FotosWidget.appex"
codesign -f -s - --entitlements Share/FotosShare.entitlements "$app/PlugIns/FotosShare.appex"
codesign -f -s - --entitlements App/Fotos.entitlements "$app"
group=group.org.homeroll.drime
rights() {   # the group belongs to all three, or the parts can't see each other's data
  for p in "$1" "$1/PlugIns/FotosShare.appex" "$1/PlugIns/FotosWidget.appex"; do
    codesign -d --entitlements - --xml "$p" 2>/dev/null | grep -qF "$group" || { echo "NOT OK: $(basename "$p") has lost the app group"; return 1; }
  done
}
rights "$app"
scripts/check-store-build.sh store "$app"
[ "$what" = upload ] || exit 0

key=$(mktemp -d); trap 'rm -rf "$key"' EXIT
(umask 077; printf '%s\n' "$ASC_KEY" >"$key/key.p8")
options() {
  cat >"$out/$1.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$1</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict></plist>
P
}
export_it() {
  options "$1"
  xcodebuild -exportArchive -archivePath "$archive" -exportPath "$out/$1" -exportOptionsPlist "$out/$1.plist" -allowProvisioningUpdates \
    -authenticationKeyPath "$key/key.p8" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID"
}
# first only signed, to look at what Apple made of it; sent only if nothing got lost
export_it export
rm -rf "$out/signed"; mkdir "$out/signed"; unzip -q "$out"/export/*.ipa -d "$out/signed"
rights "$out/signed/Payload/Fotos.app"
scripts/check-store-build.sh store "$out/signed/Payload/Fotos.app"
export_it upload
echo "Sent: build $build. App Store Connect needs some minutes before it shows it under TestFlight."
