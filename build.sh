#!/bin/bash
# Builds the server (universal: Apple silicon and Intel, macOS 12.3) and the client (Intel, macOS 10.13 for the iMac).
# Run from any folder:  bash /path/to/RemoteMonitor/build.sh
set -euo pipefail
cd "$(dirname "$0")"

OUT="build"

# Sign the server with the local certificate when it exists (keeps the Screen Recording permission
# across rebuilds); otherwise with an ad-hoc signature.
# SIGN_ID can be set from the environment (dist.sh uses an ad-hoc signature for release builds).
SIGN_ID="${SIGN_ID:-}"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="-"
  if security find-identity -p codesigning | grep -q "RemoteMonitor Local"; then SIGN_ID="RemoteMonitor Local"; fi
fi
rm -rf "$OUT"
mkdir -p "$OUT"

# Creates an .app bundle with an Info.plist around an executable.
# $1 = app name, $2 = bundle id, $3 = minimum macOS version
make_bundle() {
  local name="$1" id="$2" minos="$3"
  local app="$OUT/$name.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "Assets/$name.icns" "$app/Contents/Resources/$name.icns"
  cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>$name</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>CFBundleShortVersionString</key><string>1.2</string>
  <key>LSMinimumSystemVersion</key><string>$minos</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Streams the screen to the iMac over the local network.</string>
  <key>NSBonjourServices</key><array><string>_imacmonitor._tcp</string></array>
</dict>
</plist>
EOF
}

echo "== Server (universal, macOS 12.3) =="
SERVER_MIN="12.3"
make_bundle "RemoteMonitorServer" "local.remotemonitor.server" "$SERVER_MIN"
# The target sets the oldest macOS the server runs on; without it swiftc uses the version of this Mac.
SERVER_BIN="$OUT/RemoteMonitorServer.app/Contents/MacOS/RemoteMonitorServer"
for ARCH in arm64 x86_64; do
  # The Command Line Tools have no Intel copy of the Swift compatibility libraries. They only fix
  # Swift concurrency and parameter packs on older systems, which the server does not use.
  COMPAT=""
  if [ "$ARCH" = "x86_64" ]; then COMPAT="-runtime-compatibility-version none"; fi
  # $COMPAT is unquoted on purpose: it holds two arguments, or none.
  swiftc -swift-version 5 -O -target "$ARCH-apple-macos$SERVER_MIN" $COMPAT \
    -import-objc-header Server/CGVirtualDisplayPrivate.h \
    Server/main.swift Server/RemoteInput.swift Shared/Protocol.swift \
    -o "$OUT/server-$ARCH"
done
lipo -create "$OUT/server-arm64" "$OUT/server-x86_64" -output "$SERVER_BIN"
rm -f "$OUT/server-arm64" "$OUT/server-x86_64"
codesign --force --sign "$SIGN_ID" "$OUT/RemoteMonitorServer.app"

echo "== Client (x86_64, macOS 10.13, for the iMac) =="
make_bundle "RemoteMonitorClient" "local.remotemonitor.client" "10.13"
clang -O2 -fobjc-arc -fno-autolink -fno-modules -Wl,-dead_strip_dylibs -target x86_64-apple-macos10.13 \
  -framework Cocoa -framework ApplicationServices -framework AVFoundation -framework CoreMedia -framework QuartzCore -framework IOKit -framework VideoToolbox -framework CoreVideo -framework SystemConfiguration \
  Client/main.m \
  -o "$OUT/RemoteMonitorClient.app/Contents/MacOS/RemoteMonitorClient"
# The new SDK binds some framework symbols to Swift overlay libraries (@rpath/libswiftX.dylib)
# that macOS 10.13 does not have: point each of them to the real system framework X.
CLIENT_BIN="$OUT/RemoteMonitorClient.app/Contents/MacOS/RemoteMonitorClient"
for LIB in $(otool -L "$CLIENT_BIN" | awk '/@rpath\/libswift/ {print $1}'); do
  NAME="$(basename "$LIB" .dylib)"
  NAME="${NAME#libswift}"
  echo "relinking $LIB -> $NAME.framework"
  install_name_tool -change "$LIB" "/System/Library/Frameworks/$NAME.framework/Versions/A/$NAME" "$CLIENT_BIN"
done
codesign --force --sign - "$OUT/RemoteMonitorClient.app"

echo
echo "Build finished:"
ls -d "$OUT"/*.app
