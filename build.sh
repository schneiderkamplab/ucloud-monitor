#!/usr/bin/env bash
# Builds "ucloud-monitor.app" — a menu-bar app + live utilization dashboard,
# with an embedded WidgetKit extension (Notification Center / desktop widget).
# Uses only the system toolchain (swiftc), no Xcode project.
#
# Widget extension requirements on modern macOS (empirically established —
# see the research notes in README):
#   1. The appex binary MUST be linked with the `_NSExtensionMain` entry point
#      (what Xcode does). Without it, `WidgetBundle.main()` returns and the
#      process dies immediately.
#   2. The appex MUST be sandboxed (`com.apple.security.app-sandbox`) — the
#      system refuses unsandboxed plug-ins.
#   3. chronod only caches extensions signed with an Apple-issued identity;
#      ad-hoc appexes are silently purged. We auto-detect an "Apple
#      Development" identity from the keychain and fall back to ad-hoc.
#   4. NO other entitlements work without a provisioning profile: App Groups
#      and temporary-exception file access are silently ignored (or refused
#      by pkd) for development-signed code. Data therefore crosses the
#      sandbox through the extension's own container, which the unsandboxed
#      host writes directly (see SnapshotStore).
set -e

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT_DIR/build/ucloud-monitor.app"
APPEX_NAME="UCloudJobs.appex"
APPEX="$APP/Contents/PlugIns/$APPEX_NAME"
BUILD_DIR="$ROOT_DIR/build"

SIGN_IDENTITY_NAME="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')"
SIGN_IDENTITY="-"
if [ -n "$SIGN_IDENTITY_NAME" ]; then
  SIGN_IDENTITY="$SIGN_IDENTITY_NAME"
fi

rm -rf "$APP"
mkdir -p "$BUILD_DIR"

# Xcode's toolchain (for the App Intents metadata extraction step); optional —
# without it the widget still works, it just has no Edit-Widget pickers.
SDK_ROOT=$(xcrun -sdk macosx --show-sdk-path 2>/dev/null)
SWIFT_FRONTEND=$(xcrun -find swift-frontend 2>/dev/null)

cat > "$BUILD_DIR/const-extract-protocols.json" <<'EOF'
["AnyResolverProviding","AppEntity","AppEnum","AppExtension","AppIntent","AppIntentsPackage","AppShortcutProviding","AppShortcutsProvider","AppUnionValue","AppUnionValueCasesProviding","DynamicMigration_v1","DynamicOptionsProvider","EntityQuery","ExtensionPointDefining","IntentValueQuery","Resolver","StaticMigration_v1","TransientEntity","_AssistantIntentsProvider","_GenerativeFunctionExtractable","_IntentValueRepresentable"]
EOF

# --- host app -------------------------------------------------------------
mkdir -p "$APP/Contents/MacOS"

# UNIVERSAL=1 builds arm64 + x86_64 and lipos them (for release.sh). The
# default dev loop builds the host arch only — faster.
UNIVERSAL="${UNIVERSAL:-0}"
SWIFT_ARCHES=(arm64)
if [ "$UNIVERSAL" = "1" ]; then
  SWIFT_ARCHES=(arm64 x86_64)
fi

compile_host() {
  swiftc \
    -swift-version 5 \
    -parse-as-library \
    -target "$1-apple-macos14.0" \
    -O \
    -o "$2" \
    "$ROOT_DIR"/Sources/*.swift
}

if [ "$UNIVERSAL" = "1" ]; then
  for arch in "${SWIFT_ARCHES[@]}"; do
    compile_host "$arch" "$BUILD_DIR/host-$arch"
  done
  lipo -create "$BUILD_DIR"/host-arm64 "$BUILD_DIR"/host-x86_64 \
    -output "$APP/Contents/MacOS/ucloud-monitor"
else
  compile_host arm64 "$APP/Contents/MacOS/ucloud-monitor"
fi

cp "$ROOT_DIR/Resources/Info.plist" "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# --- widget extension -----------------------------------------------------
mkdir -p "$APPEX/Contents/MacOS"

compile_appex() {
  # The swiftc driver drops compile-time const values in link mode, and
  # appintentsmetadataprocessor needs them to extract the App Intents
  # metadata (Edit-Widget configuration). So: frontend compiles the object
  # (emitting const values), then the driver links.
  local FE="${SWIFT_FRONTEND:-}"
  if [ -n "$FE" ]; then
    "$FE" \
      -sdk "$SDK_ROOT" \
      -target "$1-apple-macos14.0" \
      -module-name UCloudWidget \
      -swift-version 5 \
      -parse-as-library \
      -application-extension \
      -O \
      -const-gather-protocols-list "$BUILD_DIR/const-extract-protocols.json" \
      -emit-const-values-path "$BUILD_DIR/appex-$1.swiftconstvalues" \
      -c "$ROOT_DIR/Widget/UCloudWidget.swift" \
        "$ROOT_DIR/Sources/WidgetSnapshot.swift" \
      -o "$BUILD_DIR/appex-$1.o" || return 1
    swiftc -target "$1-apple-macos14.0" -module-name UCloudWidget -Xlinker -e -Xlinker _NSExtensionMain -o "$2" "$BUILD_DIR/appex-$1.o"
  else
    swiftc \
      -swift-version 5 \
      -parse-as-library \
      -application-extension \
      -target "$1-apple-macos14.0" \
      -O \
      -o "$2" \
      -Xlinker -e -Xlinker _NSExtensionMain \
      "$ROOT_DIR/Widget/UCloudWidget.swift" \
      "$ROOT_DIR/Sources/WidgetSnapshot.swift"
  fi
}

if [ "$UNIVERSAL" = "1" ]; then
  for arch in "${SWIFT_ARCHES[@]}"; do
    compile_appex "$arch" "$BUILD_DIR/appex-$arch"
  done
  lipo -create "$BUILD_DIR"/appex-arm64 "$BUILD_DIR"/appex-x86_64 \
    -output "$APPEX/Contents/MacOS/ucloud-widget"
else
  compile_appex arm64 "$APPEX/Contents/MacOS/ucloud-widget"
fi

cp "$ROOT_DIR/Widget/Info.plist" "$APPEX/Contents/Info.plist"
# Every build gets a unique CFBundleVersion: pluginkit and the App Intents
# metadata importer dedupe on it, so a reused number means the system keeps
# serving the PREVIOUS extension (stale timeline code, no Edit Widget).
plutil -replace CFBundleVersion -string "$(date +%s)" "$APPEX/Contents/Info.plist"

# --- bundled UCloud CLI (onboarding: `ucloud connect --web`) -----------------
# A universal (arm64 + x86_64) build of the CLI's cli-web-login branch — the
# branch that carries the web login (`--web`: isolated browser window, reads
# the refreshToken cookie, writes tokenServer). Production cloud.sdu.dk does
# NOT accept master's `service=ucloud-cli` redirect ("Unknown service"), so
# the branch build is required. The source is archived straight from git so
# the user's checkout branch doesn't matter. The app spawns the binary for
# the browser login; it is NOT used for polling/streaming (the app talks to
# the backend API directly).
CLI_REF="${CLI_REF:-origin/cli-web-login}"
if command -v go >/dev/null 2>&1 && git -C "$ROOT_DIR/.." rev-parse --verify -q "$CLI_REF" >/dev/null; then
  CLI_OUT="$BUILD_DIR/cli"
  CLI_SRC="$BUILD_DIR/cli-src"
  rm -rf "$CLI_OUT" "$CLI_SRC"
  mkdir -p "$CLI_OUT" "$CLI_SRC"
  git -C "$ROOT_DIR/.." archive "$CLI_REF" ucloud-cli \
    provider-integration/gonja provider-integration/pgxscan provider-integration/shared \
    | tar -x -C "$CLI_SRC"
  for arch in arm64 amd64; do
    (cd "$CLI_SRC/ucloud-cli" && GOOS=darwin GOARCH="$arch" CGO_ENABLED=0 \
      go build -trimpath -ldflags "-s -w" -o "$CLI_OUT/ucloud-$arch" ./cmd/ucloud)
  done
  lipo -create "$CLI_OUT/ucloud-arm64" "$CLI_OUT/ucloud-amd64" -output "$CLI_OUT/ucloud"
  mkdir -p "$APP/Contents/Resources"
  cp "$CLI_OUT/ucloud" "$APP/Contents/Resources/ucloud"
  chmod 755 "$APP/Contents/Resources/ucloud"
  # Every bundled executable needs a valid signature (Gatekeeper).
  codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/ucloud" >/dev/null
  echo "Embedded CLI ($CLI_REF): $(lipo -archs "$APP/Contents/Resources/ucloud") ($(du -h "$APP/Contents/Resources/ucloud" | cut -f1))"
else
  echo "WARNING: go or git ref $CLI_REF not found — building WITHOUT the embedded CLI."
fi

# --- entitlements -----------------------------------------------------------
# The appex MUST be sandboxed (WidgetKit refuses to register an unsandboxed
# one) and, without a provisioning profile, that sandbox shares nothing with
# the host by file: app-group / temporary-exception entitlements are stripped
# profile-less, other apps' containers reject even reads, and preferences are
# locked down. What works is outbound HTTP — network.client is an
# UNRESTRICTED entitlement — so the extension fetches the snapshot from the
# host's loopback server (WidgetSnapshotServer / SnapshotStore.loadFromApp).
cat > "$BUILD_DIR/widget.entitlements" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
	<key>com.apple.security.network.client</key>
	<true/>
</dict>
</plist>
EOF

# --- App Intents metadata ---------------------------------------------------
# WidgetKit only offers "Edit Widget" when the extension carries App Intents
# metadata; Xcode generates it with appintentsmetadataprocessor, which we run
# by hand here (once — the output is architecture-independent). Runs BEFORE
# signing: adding files to a signed bundle invalidates its resource seal.
if [ -n "$SIGN_IDENTITY_NAME" ]; then
  cat > "$BUILD_DIR/appex-source-list" <<EOF
$ROOT_DIR/Widget/UCloudWidget.swift
$ROOT_DIR/Sources/WidgetSnapshot.swift
EOF
  echo "$BUILD_DIR/appex-arm64.swiftconstvalues" > "$BUILD_DIR/appex-constvals-list"
  XCODE_BUILD=$(xcodebuild -version 2>/dev/null | awk '/^Build:/ {print $2}')
  PROCESSOR=$(xcrun -find appintentsmetadataprocessor 2>/dev/null)
  if [ -n "$PROCESSOR" ]; then
    "$PROCESSOR" \
      --toolchain-dir "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain" \
      --module-name UCloudWidget \
      --sdk-root "$SDK_ROOT" \
      --xcode-version "$XCODE_BUILD" \
      --platform-family macOS \
      --deployment-target 14.0 \
      --target-triple arm64-apple-macos14.0 \
      --bundle-identifier dk.ucloud.monitor.widget \
      --output "$APPEX/Contents/Resources" \
      --binary-file "$APPEX/Contents/MacOS/ucloud-widget" \
      --source-file-list "$BUILD_DIR/appex-source-list" \
      --swift-const-vals-list "$BUILD_DIR/appex-constvals-list" \
      --compile-time-extraction --deployment-aware-processing --no-app-shortcuts-localization \
      --force 2>&1 | grep -E "error|Extracted no" | head -4
  fi
fi

# --- signing, inside out ----------------------------------------------------
codesign --force --sign "$SIGN_IDENTITY" --entitlements "$BUILD_DIR/widget.entitlements" "$APPEX" >/dev/null
codesign --force --sign "$SIGN_IDENTITY" "$APP" >/dev/null

echo "Built $APP (identity: $SIGN_IDENTITY_NAME)"
echo "Run it with: open \"$APP\""
echo "Add the widget via Notification Center or right-click the desktop → Edit Widgets (\"UCloud jobs\")."
