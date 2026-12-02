#!/bin/zsh
# Builds "T503 Driver.app" and installs it into /Applications (the only copy, so permissions stay in one place).
set -euo pipefail
cd "$(dirname "$0")"

APP="T503 Driver.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -target arm64-apple-macos13.0 Sources/main.swift -o "$APP/Contents/MacOS/T503Driver"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>T503 Driver</string>
  <key>CFBundleDisplayName</key><string>T503 Driver</string>
  <key>CFBundleIdentifier</key><string>local.t503driver</string>
  <key>CFBundleExecutable</key><string>T503Driver</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"

pkill -x T503Driver || true
rm -rf "/Applications/$APP"
mv "$APP" /Applications/
echo "Installed /Applications/$APP"
echo "macOS will ask for Input Monitoring and Accessibility again after each rebuild."
