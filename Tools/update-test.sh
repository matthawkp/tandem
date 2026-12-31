#!/bin/zsh
# Tries the updater (Shared/Updater.swift) for real, on this Mac: small copies of Tandem under a
# bundle identifier of their own, signed with Developer ID and notarised, updating from a folder
# instead of GitHub. Your own Tandem and its settings aren't touched. Needs what release.sh needs.
#   Tools/update-test.sh <a folder to work in> [words from the one test to run]
set -euo pipefail
cd "${0:A:h}/.."
W=${1:?a folder to work in}; ONLY=${2:-}; mkdir -p "$W"; W=${W:A}
TEAM=$(cat Support/team); REAL=$(cat Support/bundle-id); ID="$REAL.updatetest"
SIGN=$(security find-identity -v -p codesigning | awk -F'"' "/Developer ID Application: .*\\($TEAM\\)/ { print \$2; exit }")

if [[ ! -d $W/parts/bad/Tandem.app || -n ${REBUILD:-} ]]; then
  rm -rf "$W/parts" && mkdir -p "$W/parts"
  TANDEM_TEAM=$TEAM TANDEM_BUNDLE_ID=$REAL xcodegen generate --quiet
  xcodebuild -project Tandem.xcodeproj -scheme Tandem -configuration Release -derivedDataPath .xcode-update-test \
    -destination "generic/platform=macOS" -quiet CODE_SIGNING_ALLOWED=NO \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS=UPDATE_TEST build > "$W/build.log" 2>&1 || { tail -20 "$W/build.log"; exit 1; }
  print 'int main(void) { return 1; }' > "$W/parts/stub.c"
  clang -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -o "$W/parts/stub" "$W/parts/stub.c"
  make() {  # name version build
    local app="$W/parts/$1/Tandem.app"
    mkdir -p "$W/parts/$1"; ditto .xcode-update-test/Build/Products/Release/Tandem.app "$app"
    rm -rf "$app/Contents/Library"
    plutil -replace CFBundleIdentifier -string "$ID" "$app/Contents/Info.plist"
    plutil -replace CFBundleShortVersionString -string "$2" "$app/Contents/Info.plist"
    plutil -replace CFBundleVersion -string "$3" "$app/Contents/Info.plist"
    if [[ $1 == bad ]]; then cp "$W/parts/stub" "$app/Contents/MacOS/Tandem"; fi
    codesign --force --options runtime --timestamp --sign "$SIGN" "$app" 2>/dev/null
  }
  make old 1.8b1 1; make good 1.8b2 2; make bad 1.8b3 3; make plain 1.8b4 4
  for name in good bad; do
    ( ditto -c -k --keepParent "$W/parts/$name/Tandem.app" "$W/parts/$name.zip"
      xcrun notarytool submit "$W/parts/$name.zip" --keychain-profile tandem --wait --timeout 15m > "$W/parts/$name.log"
      grep -q "status: Accepted" "$W/parts/$name.log" && xcrun stapler staple -q "$W/parts/$name/Tandem.app" ) &
  done
  wait
fi

feed() {  # folder version dmg [sha]
  local size=$(stat -f %z "$3") sha=${4:-$(shasum -a 256 "$3" | cut -d' ' -f1)}
  print "[{\"tag_name\":\"v$2\",\"draft\":false,\"prerelease\":true,\"assets\":[{\"name\":\"Tandem.dmg\",\"size\":$size,\"digest\":\"sha256:$sha\",\"browser_download_url\":\"file://$3\"}]}]" > "$1/feed.json"
}
version() { plutil -extract CFBundleShortVersionString raw "$W/run/Tandem.app/Contents/Info.plist"; }
running() { pgrep -f "^$W/run/Tandem.app/Contents/MacOS/Tandem" || true; }
FAILED=0
try() {  # what app version expected-version [sha]
  [[ $1 == *$ONLY* ]] || return 0
  local dir="$W/offer"; rm -rf "$W/run" "$dir"; mkdir -p "$W/run" "$dir/image"
  ditto "$2" "$dir/image/Tandem.app"
  # Not -srcfolder, which often fails with "Resource busy" (see release.sh).
  hdiutil makehybrid -quiet -hfs -hfs-volume-name Tandem -o "$dir/Tandem.dmg" "$dir/image"
  feed "$dir" "$3" "$dir/Tandem.dmg" "${5:-}"
  ditto "$W/parts/old/Tandem.app" "$W/run/Tandem.app"
  open -n --env TANDEM_UPDATE_FEED="file://$dir/feed.json" --stderr "$dir/log" "$W/run/Tandem.app"
  local pid="" waited=0
  while [[ -z $pid && $waited -lt 20 ]]; do sleep 0.5; pid=$(running); waited=$((waited + 1)); done
  # Until it says it refused, or the helper that finishes an update has gone.
  for i in {1..90}; do
    sleep 0.5
    grep -q "wasn't installed" "$dir/log" && break
    grep -q "is in place" "$dir/log" && ! pgrep -f -- "--finish-update $W/run" >/dev/null && break
  done
  local got=$(version) up=$(running)
  local result=ok; [[ $got == $4 && -n $up ]] || { result=FAILED; FAILED=1; }
  local signature; signature=$(codesign --verify --strict -vv "$W/run/Tandem.app" 2>&1) || { result="FAILED ($signature)"; FAILED=1; }
  print "$result: $1: now $got, ${up:+running}${up:-not running}"
  grep "update:" "$dir/log" | sed 's/^/    /'
  [[ -z $up ]] || kill ${(f)up}
  sleep 1
}

# The menu bar side, which needs no other Mac, asking for nothing.
defaults write "$ID" role extend
for key in hasLaunchedBefore askedForAccessibility; do defaults write "$ID" $key -bool YES; done
for key in offersCamera brightnessKeysFollowPointer usesReceiverInput; do defaults write "$ID" $key -bool NO; done
# These copies log as Tandem too, so your own Tandem's logs are set aside meanwhile. Renamed, not
# copied, so one that's running goes on writing to its own.
LOGS=~/Library/Logs
for log in Tandem.log Tandem.previous.log; do
  [[ ! -e $LOGS/$log || -e $LOGS/$log.kept ]] || mv "$LOGS/$log" "$LOGS/$log.kept"
done
restore() {
  defaults delete "$ID" >/dev/null 2>&1
  rm -rf ~/Library/Application\ Support/"$ID"
  for log in Tandem.log Tandem.previous.log; do
    rm -f "$LOGS/$log"
    [[ ! -e $LOGS/$log.kept ]] || mv "$LOGS/$log.kept" "$LOGS/$log"
  done
}
trap restore EXIT

try "a newer version" "$W/parts/good/Tandem.app" 1.8b2 1.8b2
try "one that doesn't start is put back" "$W/parts/bad/Tandem.app" 1.8b3 1.8b1
try "one not notarised is refused" "$W/parts/plain/Tandem.app" 1.8b4 1.8b1
rm -rf "$W/parts/changed"; ditto "$W/parts/good" "$W/parts/changed"; print x >> "$W/parts/changed/Tandem.app/Contents/Resources/Tandem.icns"
try "one changed since it was signed is refused" "$W/parts/changed/Tandem.app" 1.8b2 1.8b1
try "a different version from the one offered is refused" "$W/parts/good/Tandem.app" 1.8b9 1.8b1
try "a download GitHub doesn't vouch for is refused" "$W/parts/good/Tandem.app" 1.8b2 1.8b1 0000
exit $FAILED
