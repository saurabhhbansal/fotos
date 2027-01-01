#!/bin/bash
# check-store-build.sh store|ipa <Fotos.app> – is this the build it should be? Looks into the finished app, not into the code.
#   store   for TestFlight and the App Store: no donation page, no look for new versions and no updating itself, no way to install the app elsewhere; the tips are in
#   ipa     for signer apps: the other way round
set -uo pipefail
kind=${1:-} app=${2:-}
[[ "$kind" = store || "$kind" = ipa ]] && [ -d "$app" ] || { echo "check-store-build.sh store|ipa <Fotos.app>" >&2; exit 2; }
bad=0
no() { echo "NOT OK: $*"; bad=1; }
has() { grep -raqF -e "$1" "$app"; }

for a in fotos.saurabhbansal.dev/donate fotos.saurabhbansal.dev/setup fotos.saurabhbansal.dev/download/manifest api.github.com/repos/saurabhhbansal/fotos/releases; do
  if [ "$kind" = store ]; then ! has "$a" || no "$a is in the App Store build"; else has "$a" || no "$a is missing"; fi
done
if [ "$kind" = store ]; then
  has dev.saurabhbansal.fotos.tip.small || no "the tips are missing"
  has fotos.saurabhbansal.dev/app/privacy || no "the policy's own page is not linked"
else ! has dev.saurabhbansal.fotos.tip.small || no "the tips are in the build for signer apps"; fi

# the same in both: Apple refuses an upload whose parts don't agree
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Info.plist" 2>/dev/null; }
for part in "$app" "$app/PlugIns/FotosShare.appex" "$app/PlugIns/FotosWidget.appex"; do
  [ -d "$part" ] || { no "$(basename "$part") is missing"; continue; }
  [ "$(plist "$part" ITSAppUsesNonExemptEncryption)" = false ] || no "$(basename "$part") says nothing about encryption"
  [ "$(plist "$part" CFBundleVersion)" = "$(plist "$app" CFBundleVersion)" ] || no "$(basename "$part") has another build number"
  [ "$(plist "$part" CFBundleShortVersionString)" = "$(plist "$app" CFBundleShortVersionString)" ] || no "$(basename "$part") has another version"
done
id=$(plist "$app" CFBundleIdentifier)
[ "$kind" != store ] || [ "$id" = dev.saurabhbansal.fotos ] || no "the App Store build has the app ID $id"
for part in FotosShare:share FotosWidget:widget; do
  [ "$(plist "$app/PlugIns/${part%:*}.appex" CFBundleIdentifier)" = "$id.${part#*:}" ] || no "${part%:*} does not belong to $id"
  [ "$(plist "$app/PlugIns/${part%:*}.appex" FotosID)" = "$id" ] || no "${part%:*} looks for its data elsewhere"
done
[ "$(plist "$app" FotosID)" = "$id" ] || no "the app looks for its data elsewhere"
[ -f "$app/PrivacyInfo.xcprivacy" ] || no "the privacy manifest is missing"
[ -f "$app/acknowledgements.json" ] || no "the acknowledgements are missing"
[ "$bad" -eq 0 ] && echo "$kind build $(plist "$app" CFBundleShortVersionString) ($(plist "$app" CFBundleVersion)): ok"
exit "$bad"
