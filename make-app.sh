#!/bin/zsh
# Build TimeBox Gatekeeper.app into ~/Applications
set -e
cd "$(dirname "$0")"
swift build -c release
APP="$HOME/Applications/TimeBox Gatekeeper.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Gatekeeper "$APP/Contents/MacOS/Gatekeeper"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Gatekeeper</string>
  <key>CFBundleIdentifier</key><string>io.happyendings.timebox.gatekeeper</string>
  <key>CFBundleName</key><string>TimeBox Gatekeeper</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --deep -s - "$APP"
echo "Built: $APP"
