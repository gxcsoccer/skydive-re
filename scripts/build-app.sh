#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> Building release binary"
swift build -c release

APP="$ROOT/dist/SkyDiveClone.app"
echo "==> Bundling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$ROOT/.build/release/skydive" "$APP/Contents/MacOS/SkyDiveClone"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>SkyDive Clone</string>
    <key>CFBundleExecutable</key>
    <string>SkyDiveClone</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.skydiveclone.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SkyDive Clone</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>SkyDive Clone may use macOS automation to operate apps on your behalf.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>SkyDive Clone uses the microphone for voice instructions when you turn on voice input.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>SkyDive Clone looks at your displays to understand what is on screen while it works. With several displays connected it sees all of them; set SKYDIVE_MULTI_DISPLAY=0 to limit it to the main display.</string>
</dict>
</plist>
PLIST

echo "==> Signing"
# Prefer a stable signing identity when one is available. Ad-hoc signing
# produces a new CDHash on every rebuild, and macOS ties Screen Recording /
# Accessibility grants to the code signature — so an ad-hoc rebuilt app
# silently loses its permissions and can no longer capture or click.
# Override with SKYDIVE_SIGN_IDENTITY=- to force ad-hoc.
SIGN_IDENTITY="${SKYDIVE_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    # `|| true`: with pipefail, grep finding no identity must not abort the
    # script before the ad-hoc fallback below can run (cert-less machines).
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep -oE '"(Apple Development|Developer ID Application):[^"]+"' \
        | head -n 1 | tr -d '"')" || true
fi
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="-"
fi
echo "    identity: $SIGN_IDENTITY"
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP" >/dev/null
codesign --verify --deep --strict "$APP"
echo "Built $APP"
