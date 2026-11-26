#!/bin/bash
# Claude Usage Widget: build, install and (re)start.
#   ./build.sh             build, install the login item, start the widget
#   ./build.sh uninstall   stop it and remove the app, the login item and its settings
set -euo pipefail
cd "$(dirname "$0")"

NAME="Claude Usage Widget"
BIN="ClaudeUsage"
LABEL="pt.joaomatos.claude-usage-widget"
APP="$HOME/Applications/$NAME.app"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

# Stop whatever is running first.
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
pkill -x "$BIN" 2>/dev/null || true
for _ in 1 2 3 4 5 6; do
  launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || break
  sleep 0.5
done

if [ "${1:-}" = "uninstall" ]; then
  rm -f "$AGENT"
  rm -rf "$APP"
  defaults delete "$LABEL" 2>/dev/null || true
  echo "removed: $APP and $AGENT"
  exit 0
fi

mkdir -p "$APP/Contents/MacOS" "$HOME/Library/LaunchAgents"
swiftc -O -swift-version 5 -parse-as-library -o "$APP/Contents/MacOS/$BIN" ClaudeUsageWidget.swift
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

cat > "$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$APP/Contents/MacOS/$BIN</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
</dict>
</plist>
EOF

launchctl bootstrap "$DOMAIN" "$AGENT"
echo "installed and started: $APP"
