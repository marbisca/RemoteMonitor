#!/bin/bash
# Installs the RemoteMonitor server as a LaunchAgent on the Mac mini.
# It starts at login, restarts after a crash (not after Quit from the menu bar).
set -e

APP="$HOME/Applications/RemoteMonitorServer.app"
BIN="$APP/Contents/MacOS/RemoteMonitorServer"
LABEL="local.remotemonitor.server"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/RemoteMonitorServer.log"

if [ ! -x "$BIN" ]; then
  echo "Server not found at $APP"
  exit 1
fi

# Remove the login item added earlier (the LaunchAgent replaces it)
osascript -e 'tell application "System Events" to delete login item "RemoteMonitorServer"' >/dev/null 2>&1 || true

# Unload the agent, then stop any other running copy
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
pkill RemoteMonitorServer >/dev/null 2>&1 || true
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep RemoteMonitorServer >/dev/null || break; sleep 0.5; done

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF

# Load the agent (launchd can refuse for a moment right after an unload)
for TRY in 1 2 3 4 5; do
  launchctl bootstrap "gui/$(id -u)" "$PLIST" && break
  if [ "$TRY" = 5 ]; then echo "Could not load the agent"; exit 1; fi
  sleep 1
done

sleep 2
echo "Agent installed. Running process:"
pgrep -fl RemoteMonitorServer || echo "NOT RUNNING - check $LOG"
