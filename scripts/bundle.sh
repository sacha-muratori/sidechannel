#!/bin/bash
# Build Sidechannel.app from the Swift package. Needs only the Swift toolchain
# (Command Line Tools are enough, full Xcode is not required).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/app"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/SRERadar"
# The name people see. Keep it the same as AppInfo.name in TopicStore.swift.
DISPLAY_NAME="Sidechannel"
APP="$ROOT/dist/Sidechannel.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SRERadar"
# The collector ships inside the app, so the app works without this repository.
# At launch the app copies it into the data folder (see SelfInstall.swift). Tests are left out.
mkdir -p "$APP/Contents/Resources/collector"
cp "$ROOT"/collector/collect.py "$ROOT"/collector/actions.py "$ROOT"/collector/localkeys.py "$ROOT"/collector/model_api.py \
   "$ROOT"/collector/slack_source.py "$ROOT"/collector/prompt_*.md "$ROOT"/collector/config.example.json \
   "$APP/Contents/Resources/collector/"
cp "$ROOT/app/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.sre-radar.app</string>
  <key>CFBundleName</key><string>$DISPLAY_NAME</string>
  <key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
  <key>CFBundleExecutable</key><string>SRERadar</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
# Ad-hoc signature: enough to run locally and to register as a login item.
codesign --force --sign - "$APP"
echo "Built $APP"
