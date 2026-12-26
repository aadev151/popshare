#!/bin/bash
# Compiles PopShare.swift, installs it in ~/Applications and opens it.
set -euo pipefail
cd "$(dirname "$0")"

if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple's free command line tools are missing. A window will open to install them."
  echo "When that finishes, run this again."
  xcode-select --install || true
  exit 1
fi

APP="$HOME/Applications/PopShare.app"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "Compiling..."
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos13.0" PopShare.swift -o "$WORK/PopShare"

pkill -x PopShare 2>/dev/null || true
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$WORK/PopShare" "$APP/Contents/MacOS/PopShare"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>PopShare</string>
  <key>CFBundleExecutable</key><string>PopShare</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>local.popshare</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>PopShare asks Finder which files you selected so it can share them.</string>
</dict>
</plist>
PLIST
codesign --force --sign - --identifier local.popshare "$APP"

# macOS caches icons by the app's date, so update it or System Settings keeps showing the old one.
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" || true

# A rebuilt app counts as a new app to macOS, so clear the old permission and ask again.
tccutil reset Accessibility local.popshare >/dev/null 2>&1 || true
open "$APP"
echo "Done. Turn on PopShare under System Settings > Privacy & Security > Accessibility."
