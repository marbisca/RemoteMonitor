#!/bin/bash
# Builds release zips in dist/ (ad-hoc signed, no personal certificate):
#   RemoteMonitorServer-macOS12.3.zip    for the Mac (Apple silicon or Intel, macOS 12.3 or later)
#   RemoteMonitorClient-macOS10.13.zip   for the iMac (Intel, macOS 10.13 or later)
# Run:  bash dist.sh
set -e
cd "$(dirname "$0")"

SIGN_ID="-" bash build.sh

rm -rf dist
mkdir -p dist
(cd build && ditto -c -k --keepParent RemoteMonitorServer.app ../dist/RemoteMonitorServer-macOS12.3.zip)
(cd build && ditto -c -k --keepParent RemoteMonitorClient.app ../dist/RemoteMonitorClient-macOS10.13.zip)

echo
echo "Release files:"
ls -l dist
