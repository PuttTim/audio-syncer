#!/bin/bash
# Build AudioSyncer.app, install to ~/Applications, and start it at login.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/AudioSyncer.app"
DEST="$HOME/Applications/AudioSyncer.app"
LABEL="com.local.audiosyncer"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

rm -rf build && mkdir -p "$APP/Contents/MacOS"
swiftc -O -framework IOKit -framework CoreAudio -framework AppKit -framework Carbon Sources/main.swift -o "$APP/Contents/MacOS/AudioSyncer"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>AudioSyncer</string>
  <key>CFBundleExecutable</key><string>AudioSyncer</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>AudioSyncer</string>
    <key>CFBundleURLSchemes</key><array><string>audiosyncer</string></array>
  </dict></array>
</dict></plist>
EOF
# Sign with the local "AudioSyncer Local Signing" cert if it exists, so the Accessibility
# permission survives rebuilds; otherwise fall back to ad-hoc.
if security find-certificate -c "AudioSyncer Local Signing" >/dev/null 2>&1; then
  codesign --force --sign "AudioSyncer Local Signing" "$APP"
else
  codesign --force --sign - "$APP"
fi

[ "${1:-}" = "--build-only" ] && { echo "Built $APP"; exit 0; }

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x AudioSyncer 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$DEST" && cp -R "$APP" "$DEST"

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" || true

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$DEST/Contents/MacOS/AudioSyncer</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed to $DEST and started. Grant Accessibility when prompted."
