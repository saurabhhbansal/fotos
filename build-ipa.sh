#!/bin/bash
# Baut eine unsignierte .ipa zum Sideloaden (AltStore/SideStore signieren sie mit deiner Apple-ID neu).
# Ergebnis: build-ipa/Fotos.ipa (App-Name auf dem iPhone: Fotos)
#
# Optionen:
#   (keine)                 unsigniert bauen, ad-hoc signieren, Pfad-Prüfung aktiv (für veröffentlichte IPAs)
#   --local-sign [IDENTITÄT]  Xcode-Signierung bleibt aus; danach lokal mit deinem Zertifikat signieren
#                           (ohne Angabe: erstes "Apple Development" im Schlüsselbund, sonst ad-hoc)
#                           und die Pfad-Prüfung überspringen – nur für den eigenen Gebrauch
#   --new-id                the app with the new ID (dev.saurabhbansal.fotos), a second app beside the one people have: build-ipa/Fotos-new-id.ipa
#   -h, --help              diese Hilfe
set -euo pipefail
cd "$(dirname "$0")"

LOCAL_SIGN=0
ID=dev.saurabhbansal.fotos.trial NAME=Fotos-Test
SIGN_ID="-"   # "-" = ad-hoc
while [ $# -gt 0 ]; do
  case "$1" in
    --local-sign)
      LOCAL_SIGN=1
      if [ $# -gt 1 ] && [[ "$2" != -* ]]; then SIGN_ID="$2"; shift; fi ;;
    --new-id) ID=dev.saurabhbansal.fotos NAME=Fotos-new-id ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) echo "Unbekannte Option: $1 (siehe --help)" >&2; exit 2 ;;
  esac
  shift
done
if [ "$LOCAL_SIGN" = 1 ] && [ "$SIGN_ID" = "-" ]; then
  FOUND=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)
  if [ -n "$FOUND" ]; then SIGN_ID="$FOUND"; else echo "Kein Apple-Development-Zertifikat gefunden – signiere ad-hoc."; fi
fi
echo "Signatur: $([ "$SIGN_ID" = "-" ] && echo ad-hoc || echo "$SIGN_ID")"
xcodegen generate -q
rm -rf build-ipa
if ! xcodebuild -project Fotos.xcodeproj -scheme Fotos -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build-ipa \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" FOTOS_ID="$ID" \
  OTHER_SWIFT_FLAGS="-file-prefix-map $PWD=." OTHER_CFLAGS="-ffile-prefix-map=$PWD=." \
  STRIP_INSTALLED_PRODUCT=YES DEPLOYMENT_POSTPROCESSING=YES STRIP_STYLE=non-global -quiet build > build-ipa.log 2>&1; then
  echo "BUILD FEHLGESCHLAGEN – Fehler:"
  grep -E "error:|fatal error|Stack dump|Please submit a bug report" -A5 build-ipa.log | head -80 || true
  echo "Volles Protokoll: $PWD/build-ipa.log"
  exit 1
fi
APP="build-ipa/Build/Products/Release-iphoneos/Fotos.app"
[ -d "$APP" ] || { echo "FEHLER: $APP nicht gefunden"; exit 1; }
scripts/check-store-build.sh ipa "$APP"
rm -rf Payload; mkdir Payload; cp -R "$APP" Payload/
# Ad-hoc mit Berechtigungen signieren: Sideload-Werkzeuge lesen daraus die App-Gruppe (Widget + Teilen-Erweiterung)
P=Payload/Fotos.app
scripts/sign-parts.sh "$SIGN_ID" "$ID" "$P"
# Keine Spuren des Bau-Rechners veröffentlichen (Baupfade enthalten sonst den Mac-Benutzernamen)
if [ "$LOCAL_SIGN" = 0 ] && grep -raqF -e "$HOME/" Payload; then
  echo "FEHLER: Benutzername oder Home-Pfad in der App – aus einem neutralen Ordner bauen (z. B. git clone nach /tmp/build)."
  rm -rf Payload; exit 1
fi
zip -qr "build-ipa/$NAME.ipa" Payload; rm -rf Payload
# Reads the addresses in crash reports of exactly this build
D=build-ipa/Build/Products/Release-iphoneos
if [ -d "$D/Fotos.app.dSYM" ]; then (cd "$D" && zip -qr ../../../$NAME-symbols.zip Fotos.app.dSYM); else echo "note: no symbols in this build"; fi
echo "Fertig: build-ipa/$NAME.ipa"
