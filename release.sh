#!/usr/bin/env bash
# Builds the distributable "ucloud-monitor.dmg":
#
#   1. Universal build (arm64 + x86_64) of the app, the widget extension and
#      the bundled UCloud CLI (cli-web-login branch) — via build.sh.
#   2. Re-signed with a "Developer ID Application" certificate and hardened
#      runtime, inside out (CLI → appex → app).
#   3. Notarized (notarytool) + stapled.
#   4. Drag-to-Applications .dmg, also notarized + stapled.
#
# Graceful degradation: without a Developer ID certificate the dmg is signed
# with the development identity (recipients must right-click → Open once);
# without a notarytool credential profile notarization is skipped. Both
# fallbacks print the exact setup steps.
#
# One-time setup (see also the plan notes):
#   - Certificate: Xcode → Settings → Accounts → Manage Certificates → + →
#     "Developer ID Application" (requires Apple Developer Program member-
#     ship; team GCQ5D6877R is already signed into Xcode on this machine).
#   - Notarization: create an app-specific password at appleid.apple.com
#     (Sign-In and Security → App-Specific Passwords), then:
#       xcrun notarytool store-credentials ucloud-notary
set -e

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$ROOT_DIR/dist"
APP="$BUILD_DIR/ucloud-monitor.app"
APPEX="$APP/Contents/PlugIns/UCloudJobs.appex"
DMG="$DIST_DIR/ucloud-monitor.dmg"
NOTARY_PROFILE="${NOTARY_PROFILE:-ucloud-notary}"

# --- identity ----------------------------------------------------------------
DEVID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/ {print $2; exit}')"
if [ -n "$DEVID" ]; then
  echo "Signing identity: $DEVID"
else
  echo ""
  echo "WARNING: no 'Developer ID Application' certificate in the keychain."
  echo "  Create it in Xcode → Settings → Accounts → Manage Certificates → + →"
  echo "  Developer ID Application (Apple Developer Program membership needed)."
  echo "  Falling back to the development identity: recipients must right-click"
  echo "  → Open once (Gatekeeper), and notarization will be skipped."
  echo ""
fi

# --- universal build -----------------------------------------------------------
echo "Building universal app (+ bundled CLI, + widget appex)…"
UNIVERSAL=1 bash "$ROOT_DIR/build.sh"

if [ ! -x "$APP/Contents/Resources/ucloud" ]; then
  echo ""
  echo "WARNING: the bundled UCloud CLI is missing (go or the"
  echo "  cli-web-login ref unavailable) — sign-in would not work in this dmg."
  echo ""
fi

# --- re-sign hardened, inside out ------------------------------------------------
if [ -n "$DEVID" ]; then
  ENT="$BUILD_DIR/widget.entitlements"
  echo "Re-signing with hardened runtime…"
  codesign --force --options runtime --sign "$DEVID" "$APP/Contents/Resources/ucloud"
  codesign --force --options runtime --entitlements "$ENT" --sign "$DEVID" "$APPEX"
  codesign --force --options runtime --sign "$DEVID" "$APP"
  codesign --verify --deep --strict "$APP"
fi

# --- notarize + staple the app ----------------------------------------------------
notarize() { # $1 = file to notarize and staple
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo ""
    echo "WARNING: notarytool credential profile '$NOTARY_PROFILE' not found — skipping notarization."
    echo "  One-time setup: create an app-specific password at appleid.apple.com"
    echo "  (Sign-In and Security → App-Specific Passwords), then run:"
    echo "    xcrun notarytool store-credentials $NOTARY_PROFILE"
    echo ""
    return 1
  fi
  local file="$1"
  local package="$BUILD_DIR/notary-upload.zip"
  if [ -d "$file" ]; then
    ditto -c -k --keepParent "$file" "$package"
  else
    package="$file"
  fi
  echo "Notarizing $(basename "$file") (upload + Apple scan, takes a few minutes)…"
  xcrun notarytool submit "$package" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$file"
}

NOTARIZED_APP=1
notarize "$APP" || NOTARIZED_APP=0

# --- assemble the dmg ---------------------------------------------------------
STAGING="$BUILD_DIR/dmg-staging"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING" "$DIST_DIR"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

echo "Assembling $DMG…"
hdiutil create -volname "ucloud-monitor" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null

if [ "$NOTARIZED_APP" = "1" ]; then
  # The dmg itself must be notarized so Gatekeeper approves the image too.
  notarize "$DMG" || true
fi

echo ""
echo "Done: $DMG"
if [ -z "$DEVID" ]; then
  echo "  (Development-signed — recipients: right-click → Open the first time.)"
fi
