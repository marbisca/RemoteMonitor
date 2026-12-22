#!/bin/bash
# Rebuilds the server, installs it in ~/Applications and restarts the LaunchAgent.
# Run:  bash /path/to/RemoteMonitor/update-server.sh
set -e
cd "$(dirname "$0")"

bash build.sh

pkill RemoteMonitorServer >/dev/null 2>&1 || true
sleep 1
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/RemoteMonitorServer.app"
cp -R build/RemoteMonitorServer.app "$HOME/Applications/RemoteMonitorServer.app"

bash install-server-agent.sh
