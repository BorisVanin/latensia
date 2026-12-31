#!/bin/bash
#
# Build a signed .dmg: a disk named "Latensia" with the app icon, whose window shows the app on the left and the
# Applications shortcut on the right (install = drag). Prints the .dmg path on STDOUT; notarize it
# with notarize.sh.
#
#   1. export the Developer ID signed app            (export-app.sh)
#   2. build the image and its Finder window layout  (dmgbuild + dmg-settings.py)
#   3. sign the .dmg with Developer ID Application

source "$(dirname "$0")/common.sh"

# 1. Distribution-signed app ----------------------------------------------------
app="$("$(dirname "$0")/export-app.sh")"
VERSION="$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$app/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$app/Contents/Info.plist")"
DMG="${DIST_DIR}/Latensia-${VERSION}-${BUILD}.dmg"

# 2. Image + window layout, from the settings file ------------------------------
log "creating disk image"
rm -f "$DMG"
(cd "$PROJECT_HOME" && mise exec -- dmgbuild \
    -s "$PROJECT_HOME/Distribution/dmg-settings.py" \
    -D app="$app" \
    -D icon="$app/Contents/Resources/AppIcon.icns" \
    "$VOLUME_NAME" "$DMG") >&2

# 3. Sign the container (with a secure timestamp, for notarization) -------------
log "signing dmg with '${APP_SIGN_ID}'"
codesign --force --sign "$APP_SIGN_ID" --timestamp "$DMG" >&2

log "built ${DMG}"
echo "$DMG"
