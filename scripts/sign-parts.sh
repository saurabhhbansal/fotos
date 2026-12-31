#!/bin/bash
# sign-parts.sh <identity, - for ad hoc> <FOTOS_ID> <Fotos.app> – signs the app and its parts with their rights (the app group), inner parts first.
# Xcode fills $(FOTOS_ID) into the entitlements only when it signs itself, so it is done here.
set -euo pipefail
cd "$(dirname "$0")/.."
identity=$1 id=$2 app=$3
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
sign() {
  sed "s/\$(FOTOS_ID)/$id/g" "$1" >"$dir/rights.plist"
  ! grep -q 'FOTOS_ID' "$dir/rights.plist" || { echo "sign-parts.sh: $1 not filled in" >&2; exit 1; }
  codesign -f -s "$identity" --entitlements "$dir/rights.plist" "$2"
}
sign Widget/FotosWidget.entitlements "$app/PlugIns/FotosWidget.appex"
sign Share/FotosShare.entitlements "$app/PlugIns/FotosShare.appex"
sign App/Fotos.entitlements "$app"
