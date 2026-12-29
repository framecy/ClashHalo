#!/bin/bash
# package.sh
# Creates a signed (and optionally notarized) DMG for distribution with a
# Developer ID certificate. Local ad-hoc packaging stays in make.sh.
# NOTE: does NOT bump CURRENT_PROJECT_VERSION (that is make.sh's job).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$PROJECT_DIR/build"
if [ -z "${TEAM_ID:-}" ] || [ -z "${SIGNING_IDENTITY:-}" ]; then
    echo "❌ Distribution packaging requires TEAM_ID and SIGNING_IDENTITY (Developer ID Application)." >&2
    echo "   Example: TEAM_ID=ABCDE12345 SIGNING_IDENTITY='Developer ID Application: Example (ABCDE12345)' bash Scripts/package.sh" >&2
    exit 1
fi

# DMG 名带版本号，与 make.sh 命名一致；版本唯一来源是 pbxproj。
VERSION=$(grep -oE 'MARKETING_VERSION = [0-9.]+' "$PROJECT_DIR/ClashHalo.xcodeproj/project.pbxproj" | head -1 | awk '{print $3}')
BUILD_NUM=$(grep -oE 'CURRENT_PROJECT_VERSION = [0-9]+' "$PROJECT_DIR/ClashHalo.xcodeproj/project.pbxproj" | head -1 | awk '{print $3}')
DMG_NAME="ClashHalo_v${VERSION}_build_${BUILD_NUM}_mac.dmg"
APP="$BUILD_DIR/dd/Build/Products/Release/ClashHalo.app"

echo "=== ClashHalo Package ==="

# Step 1: Release build. (The old "$SCRIPT_DIR/build.sh" call was a dead link —
# that script never existed. Build directly with xcodebuild, same layout as
# make.sh. Plain xcodebuild does NOT embed the Helper, so compile + embed it
# below; a distribution app without the Helper cannot install TUN.)
if [ ! -d "$APP" ]; then
    echo "[1/4] Building (xcodebuild Release)..."
    mkdir -p "$BUILD_DIR"
    if ! xcodebuild -project "$PROJECT_DIR/ClashHalo.xcodeproj" -scheme ClashHalo \
        -configuration Release -derivedDataPath "$BUILD_DIR/dd" \
        -destination 'platform=macOS,arch=arm64' \
        CODE_SIGNING_ALLOWED=NO build > "$BUILD_DIR/package-build.log" 2>&1; then
        echo "❌ xcodebuild failed — last 40 lines of $BUILD_DIR/package-build.log:"
        tail -40 "$BUILD_DIR/package-build.log"
        exit 1
    fi
else
    echo "[1/4] Using existing build..."
fi
[ -d "$APP" ] || { echo "❌ Release app not found: $APP"; exit 1; }

echo "      Building + embedding Helper (macOS 14.0 target)..."
# P0-1: production Helper must anchor Apple's signature and the Team ID. The
# source-tree Helper-Info.plist stays identifier-only for local ad-hoc builds;
# this generated plist is the distribution truth.
HELPER_PLIST="$BUILD_DIR/Helper-Info.plist"
mkdir -p "$BUILD_DIR"
cat > "$HELPER_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.clashhalo.helper</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>ClashHaloHelper</string>
    <key>CFBundleVersion</key><string>$(plutil -extract CFBundleVersion raw "$PROJECT_DIR/Helper-Info.plist" 2>/dev/null || echo 1.0.36)</string>
    <key>SMAuthorizedClients</key>
    <array>
        <string>anchor apple generic and identifier "com.clashhalo.app" and certificate leaf[subject.OU] = "$TEAM_ID"</string>
    </array>
</dict>
</plist>
EOF
swiftc \
    "$PROJECT_DIR/Sources/Helper/main.swift" "$PROJECT_DIR/Sources/XPC/ProxyManager.swift" "$PROJECT_DIR/Sources/XPC/HelperProtocol.swift" \
    -target arm64-apple-macosx14.0 -O \
    -o "$APP/Contents/MacOS/com.clashhalo.helper" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$HELPER_PLIST"
chmod 755 "$APP/Contents/MacOS/com.clashhalo.helper"

# Step 2: Code sign.
# mihomo MUST NOT get hardened runtime (--options runtime): it blocks the
# AF_SYSTEM sockets (utun creation) mihomo needs for TUN even as root.
# Sign nested binaries first, then the bundle WITHOUT --deep — --deep would
# re-sign mihomo with runtime and break TUN (see make.sh signing comments).
echo "[2/4] Code signing..."
# Embed the pinned repo kernel into Contents/MacOS/mihomo (xcodebuild alone does
# not copy it; previously package.sh wrote a manifest for a binary that was never
# inside the bundle).
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
rm -f "$APP/Contents/Resources/kernel-manifest.json"
if [ -s "$PROJECT_DIR/Resources/Kernel/mihomo" ]; then
    cp "$PROJECT_DIR/Resources/Kernel/mihomo" "$APP/Contents/MacOS/mihomo"
    chmod 755 "$APP/Contents/MacOS/mihomo"
else
    echo "⚠️ WARN: in-repo kernel missing ($PROJECT_DIR/Resources/Kernel/mihomo)" >&2
fi
codesign --force --verify --verbose \
    --options runtime \
    --sign "$SIGNING_IDENTITY" \
    "$APP/Contents/MacOS/com.clashhalo.helper"
if [ -f "$APP/Contents/MacOS/mihomo" ]; then
    codesign --force --verify --verbose \
        --sign "$SIGNING_IDENTITY" \
        "$APP/Contents/MacOS/mihomo"
    # P0-3: hash AFTER signing — codesign rewrites the Mach-O and changes SHA-256.
    KERNEL_HASH=$(shasum -a 256 "$APP/Contents/MacOS/mihomo" | awk '{print $1}')
    KERNEL_VERSION=$("$APP/Contents/MacOS/mihomo" -v 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    printf '[{"sha256":"%s","version":"%s","source":"bundled"}]\n' \
        "$KERNEL_HASH" "${KERNEL_VERSION:-unknown}" > "$APP/Contents/Resources/kernel-manifest.json"
    echo "      Embedded kernel manifest: $KERNEL_VERSION $KERNEL_HASH"
fi
codesign --force --verify --verbose \
    --options runtime \
    --entitlements "$PROJECT_DIR/ClashHalo.entitlements" \
    --sign "$SIGNING_IDENTITY" \
    "$APP"

# Verify signature
codesign --verify --deep --strict "$APP"
if [ -f "$APP/Contents/MacOS/mihomo" ]; then
    ACTUAL_KERNEL_HASH=$(shasum -a 256 "$APP/Contents/MacOS/mihomo" | awk '{print $1}')
    grep -q "$ACTUAL_KERNEL_HASH" "$APP/Contents/Resources/kernel-manifest.json" || {
        echo "❌ KERNEL MANIFEST MISMATCH after signing: $ACTUAL_KERNEL_HASH" >&2
        exit 1
    }
fi
echo "  Signing complete"

# Step 3: Create DMG
echo "[3/4] Creating DMG..."
rm -f "$BUILD_DIR/$DMG_NAME"
hdiutil create \
    -volname "ClashHalo v${VERSION}" \
    -srcfolder "$APP" \
    -ov -format UDZO \
    "$BUILD_DIR/$DMG_NAME"
echo "  DMG created at $BUILD_DIR/$DMG_NAME"

# Step 4: Notarize (if NOTARIZE=true)
if [ "${NOTARIZE:-false}" = "true" ]; then
    echo "[4/4] Notarizing..."
    xcrun notarytool submit "$BUILD_DIR/$DMG_NAME" \
        --apple-id "$APPLE_ID" \
        --team-id "${TEAM_ID:-}" \
        --password "$APPLE_APP_SPECIFIC_PASSWORD" \
        --wait
    # Staple the ticket so Gatekeeper validates offline (notarization alone
    # leaves the DMG dependent on an online check at first open).
    xcrun stapler staple "$BUILD_DIR/$DMG_NAME"
    echo "  Notarized and stapled"
else
    echo "[4/4] Skipping notarization (set NOTARIZE=true to notarize)"
fi

echo "=== Package complete ==="
