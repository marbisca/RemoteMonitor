#!/bin/bash
# Rebuilds the server, installs it in ~/Applications and restarts the LaunchAgent.
# Run:  bash /path/to/RemoteMonitor/update-server.sh
set -e
cd "$(dirname "$0")"

bash build.sh

# Unload the LaunchAgent first, otherwise launchd restarts the server while the app is being replaced.
launchctl bootout "gui/$(id -u)/local.remotemonitor.server" >/dev/null 2>&1 || true
pkill RemoteMonitorServer >/dev/null 2>&1 || true
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep RemoteMonitorServer >/dev/null || break; sleep 0.5; done

mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/RemoteMonitorServer.app"
cp -R build/RemoteMonitorServer.app "$HOME/Applications/RemoteMonitorServer.app"

bash install-server-agent.sh
