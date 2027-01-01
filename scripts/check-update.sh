#!/bin/bash
# check-update.sh [Fotos.ipa] – the app's own way of signing an update (App/Update), compared with Apple's codesign. On a Mac, without any real certificate.
#   nothing     a small app with an extension, made here
#   Fotos.ipa   the real file: can the app that people have bring this one in?
set -euo pipefail
[ $# -eq 0 ] || set -- "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")/.."
w=$(mktemp -d); key="$w/check.keychain"
trap 'security delete-keychain "$key" >/dev/null 2>&1 || true; rm -rf "$w"' EXIT
swiftc -O -parse-as-library App/Core/AppVersion.swift App/Update/{ZipFile,CodeSign,AppRepack,InstallServer}.swift scripts/check-update.swift -o "$w/check"
"$w/check" rules

# Certificates like Apple's: a root, one between, and the developer's
cd "$w"
cat >ca.cnf <<C
[req]
distinguished_name = d
[d]
[mid]
basicConstraints = critical,CA:true
1.2.840.113635.100.6.2.1 = DER:0500
[leaf]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
[root]
basicConstraints = critical,CA:true
C
name="Apple Development: Fotos Check (ABCDE12345)"
openssl req -x509 -newkey rsa:2048 -nodes -keyout root.key -out root.pem -days 30 -subj "/CN=Check Root" -config ca.cnf -extensions root 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout mid.key -out mid.csr -subj "/CN=Check Developer Relations" -config ca.cnf 2>/dev/null
openssl x509 -req -in mid.csr -CA root.pem -CAkey root.key -CAcreateserial -out mid.pem -days 30 -extfile ca.cnf -extensions mid 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout leaf.key -out leaf.csr -subj "/CN=$name/OU=TESTTEAM01/O=Check" -config ca.cnf 2>/dev/null
openssl x509 -req -in leaf.csr -CA mid.pem -CAkey mid.key -CAcreateserial -out leaf.pem -days 20 -extfile ca.cnf -extensions leaf 2>/dev/null
for c in root mid leaf; do openssl x509 -in $c.pem -outform DER -out $c.der; done
openssl rsa -in leaf.key -outform DER -out leaf-key.der 2>/dev/null
# (the Mac's keychain only knows the old way of locking such a file)
old=(); openssl pkcs12 -export -help 2>&1 | grep -q -- -legacy && old=(-legacy)
openssl pkcs12 -export ${old[@]+"${old[@]}"} -inkey leaf.key -in leaf.pem -certfile mid.pem -out leaf.p12 -passout pass:check
security create-keychain -p check "$key"; security unlock-keychain -p check "$key"
security import leaf.p12 -k "$key" -P check -T /usr/bin/codesign >/dev/null
security import root.pem -k "$key" >/dev/null 2>&1 || true
security set-key-partition-list -S apple-tool:,apple: -s -k check "$key" >/dev/null
security list-keychains -d user -s "$key" $(security list-keychains -d user | tr -d '"')

plist() { /usr/libexec/PlistBuddy -c "$2" "$1" >/dev/null; }
rights() {   # file, app ID, what it may do
  /usr/libexec/PlistBuddy -c "Add :application-identifier string TESTTEAM01.$2" -c "Add :com.apple.developer.team-identifier string TESTTEAM01" \
    -c "Add :get-task-allow bool $3" -c "Add :com.apple.security.application-groups array" -c "Add :com.apple.security.application-groups:0 string group.com.example.signed" \
    -c "Add :keychain-access-groups array" -c "Add :keychain-access-groups:0 string TESTTEAM01.$2" "$1" >/dev/null
}
mkdir release installed
if [ $# -gt 0 ]; then
  unzip -q "$1" -d release
  cp "$1" release.ipa
else
  app=release/Payload/Fotos.app; mkdir -p $app/en.lproj $app/PlugIns/FotosShare.appex/en.lproj $app/Model.mlmodelc
  echo 'int main(void) { return 0; }' >main.c
  for to in Fotos PlugIns/FotosShare.appex/FotosShare; do xcrun --sdk iphoneos clang -target arm64-apple-ios26.0 main.c -o "$app/$to"; done
  echo 'APPL????' >$app/PkgInfo; head -c 3000000 /dev/urandom >$app/Model.mlmodelc/weights.bin; echo '"a" = "b";' | tee $app/en.lproj/Localizable.strings >$app/PlugIns/FotosShare.appex/en.lproj/Localizable.strings
  one() { plist "$1/Info.plist" "Add :CFBundleIdentifier string $2"; plist "$1/Info.plist" "Add :CFBundleExecutable string $3"; plist "$1/Info.plist" "Add :CFBundleShortVersionString string 1.4"
    plist "$1/Info.plist" "Add :CFBundleVersion string 20"; plist "$1/Info.plist" "Add :FotosID string org.homeroll.drime"; plist "$1/Info.plist" "Add :MinimumOSVersion string 26.0"; plist "$1/Info.plist" "Add :CFBundleDisplayName string Fotos"; }
  one $app org.homeroll.drime Fotos; one $app/PlugIns/FotosShare.appex org.homeroll.drime.share FotosShare
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups array" -c "Add :com.apple.security.application-groups:0 string group.org.homeroll.drime" own.plist >/dev/null
  codesign -f -s - --entitlements own.plist $app/PlugIns/FotosShare.appex; codesign -f -s - --entitlements own.plist $app
  (cd release && zip -qr ../release.ipa Payload)
fi

# The app as somebody has it: an older one, signed by a signer app with an ID of its own
cp -R release/Payload/Fotos.app installed/Fotos.app
app=installed/Fotos.app
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" $app/Info.plist); beta=$(/usr/libexec/PlistBuddy -c "Print :FotosBeta" $app/Info.plist 2>/dev/null || true)
plist $app/Info.plist "Set :CFBundleVersion 1"; plist $app/Info.plist "Set :CFBundleIdentifier com.example.signed"; plist $app/Info.plist "Set :CFBundleDisplayName My Fotos"
rights main.rights com.example.signed true
rm -f profile.plist
/usr/libexec/PlistBuddy -c "Add :Name string Check" -c "Add :TeamIdentifier array" -c "Add :TeamIdentifier:0 string TESTTEAM01" -c "Add :ExpirationDate date $(LC_ALL=C date -v+10d '+%a %b %d %T %Z %Y')" \
  -c "Add :DeveloperCertificates array" -c "Import :DeveloperCertificates:0 leaf.der" -c "Add :Entitlements dict" -c "Add :Entitlements:application-identifier string TESTTEAM01.*" \
  -c "Add :Entitlements:com.apple.developer.team-identifier string TESTTEAM01" -c "Add :Entitlements:get-task-allow bool true" -c "Add :Entitlements:keychain-access-groups array" -c "Add :Entitlements:keychain-access-groups:0 string TESTTEAM01.*" \
  -c "Add :Entitlements:com.apple.security.application-groups array" -c "Add :Entitlements:com.apple.security.application-groups:0 string group.com.example.signed" profile.plist >/dev/null
(printf 'signed'; cat profile.plist; printf 'by Apple') >$app/embedded.mobileprovision
for p in $app/PlugIns/*.appex; do
  end=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$p/Info.plist"); end=com.example.signed.${end##*.}
  plist "$p/Info.plist" "Set :CFBundleIdentifier $end"; plist "$p/Info.plist" "Set :CFBundleVersion 1"
  rights "$(basename "$p").rights" "$end" true
  codesign -f -s "$name" --keychain "$key" --timestamp=none --entitlements "$(basename "$p").rights" "$p"
done
codesign -f -s "$name" --keychain "$key" --timestamp=none --entitlements main.rights $app

./check make release.ipa installed/Fotos.app "$version${beta:+-beta.$beta}" signed.ipa
mkdir signed; unzip -q signed.ipa -d signed

# Apple's own signature over the same files
cp -R signed reference
sign() {   # bundle, rights
  id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$1/Info.plist")
  codesign -f -s "$name" --keychain "$key" --timestamp=none --generate-entitlement-der --entitlements "$2" \
    -r="designated => identifier \"$id\" and anchor apple generic and certificate leaf[subject.CN] = \"$name\" and certificate 1[field.1.2.840.113635.100.6.2.1]" "$1"
}
for p in reference/Payload/Fotos.app/PlugIns/*.appex; do sign "$p" "$(basename "$p").rights"; done
sign reference/Payload/Fotos.app main.rights
./check same signed/Payload/Fotos.app reference/Payload/Fotos.app
for part in "" $(cd signed/Payload/Fotos.app && ls -d PlugIns/*.appex); do
  ./check split "signed/Payload/Fotos.app/$part"
  openssl cms -verify -binary -inform DER -in part.cms -content part.list -CAfile root.pem -purpose any >/dev/null 2>part.log || { cat part.log; echo "NOT OK: the signature of ${part:-the app}"; exit 1; }
done
# (Apple's own word: everything fits; that nobody trusts the root of this check is right)
said=$(codesign --verify --deep --strict --verbose=2 signed/Payload/Fotos.app 2>&1 || true); echo "$said"
! grep -qE "modified|invalid|missing|not signed|unsealed|altered|malformed|broken" <<<"$said" || { echo "NOT OK: codesign"; exit 1; }
echo "update $version: ok"
