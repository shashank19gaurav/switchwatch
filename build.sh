#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="SwitchWatch"
BIN_NAME="SwitchWatch"
BUNDLE_ID="io.github.switchwatch.SwitchWatch"
APP="build/$APP_NAME.app"
BINARY="$APP/Contents/MacOS/$BIN_NAME"
SWIFT="${SWIFT:-swiftc}"
TARGET="${TARGET:-arm64-apple-macos13.0}"

REQUIRED_ASSETS=(
    "Assets/app-icon-512.png"
    "Assets/menu-normal-18.png"
    "Assets/menu-normal-18@2x.png"
    "Assets/menu-alert-colored-18.png"
    "Assets/menu-alert-colored-18@2x.png"
)
for asset in "${REQUIRED_ASSETS[@]}"; do
    if [ ! -f "$asset" ]; then
        echo "error: missing required shipping asset: $asset" >&2
        exit 1
    fi
done

# Exactly one app bundle is produced. The mouse helper is the same signed
# executable in a bounded child process, not a second bundle.
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses" "$APP/Contents/Resources/Icons"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp Licenses/*.txt "$APP/Contents/Resources/Licenses/"
cp config.sample.json "$APP/Contents/Resources/config.sample.json"
cp Assets/menu-normal-18.png \
   Assets/menu-normal-18@2x.png \
   Assets/menu-alert-colored-18.png \
   Assets/menu-alert-colored-18@2x.png \
   "$APP/Contents/Resources/Icons/"

ICONSET="$(mktemp -d)/AppIcon.iconset"
trap 'rm -rf "$(dirname "$ICONSET")"' EXIT
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Assets/app-icon-512.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    if [ "$double" -le 512 ]; then
        sips -z "$double" "$double" Assets/app-icon-512.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
    fi
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>SwitchWatch</string>
    <key>CFBundleExecutable</key>
    <string>SwitchWatch</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.switchwatch.SwitchWatch</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SwitchWatch</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>SwitchWatch lists connected Bluetooth accessories and notices when they disconnect.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

"$SWIFT" -swift-version 5 -parse-as-library -O \
    -target "$TARGET" \
    Sources/*.swift Tests/*.swift \
    -framework AppKit \
    -framework CoreAudio \
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework IOBluetooth \
    -framework IOKit \
    -framework Network \
    -framework Security \
    -framework ServiceManagement \
    -framework SwiftUI \
    -framework UserNotifications \
    -o "$BINARY"

BUILD_INFO="$(vtool -show-build "$BINARY")"
printf '%s\n' "$BUILD_INFO"
if ! printf '%s\n' "$BUILD_INFO" | grep -q "minos 13.0"; then
    echo "error: Mach-O minimum is not macOS 13.0 (target: $TARGET)" >&2
    exit 1
fi

# Ad-hoc by default. Set CODESIGN_IDENTITY (or the repo-local git config
# switchwatch.codesignIdentity) to a personal/Developer ID identity to keep
# the same code identity (and its TCC grants) across rebuilds.
IDENTITY="${CODESIGN_IDENTITY:-$(git config --local --get switchwatch.codesignIdentity 2>/dev/null || true)}"
IDENTITY="${IDENTITY:--}"
codesign --force --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"

echo "Built $PWD/$APP"
echo "Bundle ID: $BUNDLE_ID"
echo "Signed with: $IDENTITY"
