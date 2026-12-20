#!/bin/zsh
# Build phase of the Tandem target (project.yml): packs the TandemAudio driver into
# Contents/Library/Audio/Tandem Speakers.pkg inside Tandem.app, which Tandem opens in the
# macOS Installer when sound is first turned on.
#
# The driver goes in signed with Developer ID and the package with Developer ID Installer, when
# those are in the keychain (the Installer and coreaudiod accept nothing less from a download).
# Without them the package is unsigned: fine for trying a build on your own Mac.
set -euo pipefail

DRIVER="$BUILT_PRODUCTS_DIR/TandemAudio.driver"
DEST="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Library/Audio"
WORK="$DERIVED_FILE_DIR/driver-pkg"
INSTALLER="$SRCROOT/Audio/Installer"
PKG_ID="${TANDEM_BUNDLE_ID}.Audio.pkg"

[[ -d $DRIVER ]] || { echo "error: $DRIVER wasn't built"; exit 1; }
rm -rf "$WORK" && mkdir -p "$WORK/root/Library/Audio/Plug-Ins/HAL" "$WORK/resources" "$DEST"
ditto "$DRIVER" "$WORK/root/Library/Audio/Plug-Ins/HAL/TandemAudio.driver"

identity() {
  local args=(-v)
  [[ -n ${2:-} ]] && args+=(-p "$2")
  security find-identity "${args[@]}" | awk -F'"' "/$1: .*\\(${DEVELOPMENT_TEAM}\\)/ { print \$2; exit }"
}
APP_ID=$(identity "Developer ID Application" codesigning)
PKG_SIGNER=$(identity "Developer ID Installer")
if [[ -n $APP_ID ]]; then
  codesign --force --sign "$APP_ID" --timestamp --options runtime "$WORK/root/Library/Audio/Plug-Ins/HAL/TandemAudio.driver"
else
  echo "warning: no Developer ID Application certificate: Tandem Speakers keeps its build signature"
fi

pkgbuild --analyze --root "$WORK/root" "$WORK/component.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$WORK/component.plist"
pkgbuild --root "$WORK/root" --component-plist "$WORK/component.plist" --identifier "$PKG_ID" \
  --version "$TANDEM_AUDIO_VERSION" --install-location / --scripts "$INSTALLER/scripts" --quiet "$WORK/driver.pkg"

cp "$INSTALLER/welcome.html" "$WORK/resources/"
sed -e "s/PKG_ID/$PKG_ID/g" -e "s/PKG_VERSION/$TANDEM_AUDIO_VERSION/g" "$INSTALLER/distribution.xml" > "$WORK/distribution.xml"
OUT="$DEST/Tandem Speakers.pkg"
if [[ -n $PKG_SIGNER ]]; then
  productbuild --distribution "$WORK/distribution.xml" --resources "$WORK/resources" --package-path "$WORK" \
    --sign "$PKG_SIGNER" --timestamp --quiet "$OUT"
else
  echo "warning: no Developer ID Installer certificate: Tandem Speakers.pkg is unsigned"
  productbuild --distribution "$WORK/distribution.xml" --resources "$WORK/resources" --package-path "$WORK" --quiet "$OUT"
fi
echo "Tandem Speakers.pkg, driver version $TANDEM_AUDIO_VERSION"
