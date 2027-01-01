#!/bin/bash
# Builds the release app for iPhone and packs it as an unsigned IPA. The sideloading tool signs it with the owner's Apple ID.
set -uo pipefail
ROOT="$PWD"
mkdir -p out/files
START=$(date +%s)
xcodebuild build -project Fluxora.xcodeproj -scheme Fluxora -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO COMPILER_INDEX_STORE_ENABLE=NO > out/full.log 2>&1
STATUS=$?
{
  echo "app build  exit: $STATUS  seconds: $(( $(date +%s) - START ))"
  grep -E "error:|\.metal:[0-9]+:[0-9]+: warning" out/full.log | sed -E "s#$ROOT/##" | sort -u | awk '{ split($0, a, ": error"); if (n[a[1]]++ < 2) print substr($0, 1, 460) }' | head -150
  echo "--- warnings"
  grep -E "^/.*warning:" out/full.log | sed -E "s#$ROOT/##" | grep -v FluxoraKit | sort -u | cut -c1-260 | head -40
} > out/summary.txt
if [ $STATUS -eq 0 ]; then
  APP="$ROOT/build/dd/Build/Products/Release-iphoneos/Fluxora.app"
  rm -rf build/ipa && mkdir -p build/ipa/Payload && cp -R "$APP" build/ipa/Payload/
  (cd build/ipa && zip -qry "$ROOT/out/files/Fluxora.ipa" Payload)
  {
    echo "--- package"
    ls -l out/files/Fluxora.ipa | awk '{ print "ipa bytes:", $5 }'
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' -c 'Print :CFBundleShortVersionString' -c 'Print :MinimumOSVersion' "$APP/Info.plist"
    lipo -info "$APP/Fluxora"
    du -sh "$APP" | cut -f1
    find "$APP" -maxdepth 2 | sed "s#$APP##" | head -40
  } >> out/summary.txt 2>&1
fi
tail -c 200000 out/full.log > out/tail.log && rm out/full.log
cat out/summary.txt
exit $STATUS
