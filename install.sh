#!/bin/bash
# Builds OnCall Light.app and registers its background LaunchAgent at login.
#
# Usage:
#   HUE_BRIDGE=192.168.1.20 HUE_KEY=<key> HUE_LIGHT=<light-uuid> ./install.sh
# Optional: MIC_APPS=com.microsoft.teams  RED_BRIGHTNESS=60
#
# Uninstall:
#   ~/.local/bin/oncall-light --unregister
#   rm -rf ~/Applications/"OnCall Light.app" ~/.local/bin/oncall-light ~/Library/LaunchAgents/local.oncall-light.plist
set -euo pipefail

: "${HUE_BRIDGE:?set HUE_BRIDGE to the bridge IP}"
: "${HUE_KEY:?set HUE_KEY to your Hue application key}"
: "${HUE_LIGHT:?set HUE_LIGHT to the light ID (UUID)}"

LABEL="local.oncall-light"
APP_NAME="OnCall Light"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/$APP_NAME.app"
APP_BIN="$APP/Contents/MacOS/$APP_NAME"
AGENT_PLIST="$APP/Contents/Library/LaunchAgents/$LABEL.plist"
LEGACY_PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
BIN="$HOME/.local/bin/oncall-light"
LOG="$HOME/Library/Logs/oncall-light.log"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

command -v swiftc >/dev/null || { echo "swiftc not found. Run: xcode-select --install" >&2; exit 1; }

# Clean up any legacy LaunchAgent or previously registered SMAppService agent
if [ -f "$LEGACY_PLIST" ]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$LEGACY_PLIST"
fi
if [ -f "$AGENT_PLIST" ] && [ -x "$APP_BIN" ]; then
  "$APP_BIN" --unregister 2>/dev/null || true
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchAgents" "$(dirname "$BIN")" "$(dirname "$LOG")"
swiftc -O "$SRC_DIR/oncall-light.swift" -o "$APP_BIN"
if [ -f "$SRC_DIR/assets/AppIcon.icns" ]; then
  cp "$SRC_DIR/assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSBackgroundOnly</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>OnCall Light communicates with your Philips Hue bridge on the local network to turn your light red while you are on a call.</string>
</dict>
</plist>
EOF

cat > "$AGENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>BundleProgram</key><string>Contents/MacOS/$APP_NAME</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HUE_BRIDGE</key><string>$HUE_BRIDGE</string>
    <key>HUE_KEY</key><string>$HUE_KEY</string>
    <key>HUE_LIGHT</key><string>$HUE_LIGHT</string>
    <key>MIC_APPS</key><string>${MIC_APPS:-}</string>
    <key>RED_BRIGHTNESS</key><string>${RED_BRIGHTNESS:-100}</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
chmod 600 "$AGENT_PLIST"   # holds the Hue key

codesign --force --sign - "$APP_BIN" >/dev/null 2>&1
codesign --force --sign - "$APP" >/dev/null 2>&1
touch "$APP"
if [ -x "$LSREGISTER" ]; then "$LSREGISTER" -f "$APP"; fi
rm -f "$BIN"
ln -s "$APP_BIN" "$BIN"
echo "Built $APP"

if ! curl -sfk --max-time 5 -H "hue-application-key: $HUE_KEY" \
     "https://$HUE_BRIDGE/clip/v2/resource/light/$HUE_LIGHT" >/dev/null; then
  echo "Warning: couldn't read light $HUE_LIGHT from $HUE_BRIDGE. Check the IP, key and light ID." >&2
fi

"$APP_BIN" --register
echo "Running. Log: $LOG   (tail -f \"$LOG\")"
