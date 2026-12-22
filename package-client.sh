#!/bin/bash
# Builds the iMac client, zips it under a unique name and serves it over HTTP on port 8000,
# so the iMac can download it with Safari.
# Run:  bash package-client.sh
set -e

ROOT="$(cd "$(dirname "$0")" && pwd)"
SHARE="$ROOT/build/share"
ZIP="RMClient-$(date +%H%M%S).zip"

bash "$ROOT/build.sh"

mkdir -p "$SHARE"
rm -f "$SHARE"/*.zip
(cd "$ROOT/build" && ditto -c -k --keepParent RemoteMonitorClient.app "$SHARE/$ZIP")

# Address of this Mac on the first active interface that has one (Ethernet cable first).
IP=""
for IF in en0 en1 en2 en3 en4 en5; do
  IP="$(ipconfig getifaddr "$IF" 2>/dev/null || true)"
  [ -n "$IP" ] && break
done

echo
echo "Ready. On the iMac open in Safari:  http://${IP:-<address of this Mac>}:8000/$ZIP"
echo "Press Ctrl+C here when the download is done."
cd "$SHARE"
python3 -m http.server 8000
