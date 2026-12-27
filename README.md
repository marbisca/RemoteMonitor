# Remote Monitor: use an old iMac as a wired external monitor

Turns an old iMac into a wired external monitor for a Mac. The Mac creates a virtual 1920x1080 display, captures it, encodes it as H.264 and sends it over an Ethernet cable to the iMac, which shows it full screen. Keyboard and mouse stay on the Mac; the iMac only displays the picture.

- **Server** (menu-bar app, runs on the Mac): virtual display, ScreenCaptureKit capture, VideoToolbox H.264 encoder, TCP + Bonjour.
- **Client** (kiosk app, runs on the iMac): receives the stream and shows it on a borderless full-screen window, hides the pointer, turns the iMac screen off when the Mac stops sending and back on when it returns.

The virtual display uses private CoreGraphics classes (`CGVirtualDisplay`), so the server cannot be distributed through the App Store.

## Quick start

1. **Cable.** Connect the two computers with an Ethernet cable.
2. **On the Mac**
   - Download `RemoteMonitorServer-macOS12.3.zip` from the latest release, unzip it and move the app to Applications.
   - Open it. macOS blocks it because it is not notarized: go to System Settings → Privacy & Security, scroll down and click **Open Anyway** (macOS 12: System Preferences → Security & Privacy → General).
   - Follow the setup window: allow Screen Recording, restart the app, tick **Start at login**.
3. **On the iMac**
   - Download `RemoteMonitorClient-macOS10.13.zip`, unzip it and move the app to Applications.
   - Open it with right-click → Open.
   - Add it to System Preferences → Users & Groups → Login Items.

The picture appears on the iMac after a few seconds. If it stays black, set the fixed addresses described in [Connecting the two computers with a cable](#connecting-the-two-computers-with-a-cable).

## Requirements

| | Server | Client |
|---|---|---|
| Computer | Mac with Apple silicon, or Intel Mac (not tested) | Intel Mac (tested on an iMac 11,2, 4 GB) |
| macOS | 12.3 Monterey or later (tested on macOS 27) | 10.13 High Sierra or later (tested on 10.13.6) |
| Permission | Screen Recording | none |
| Network | Ethernet port (cable to the iMac) | Ethernet port |

Both computers need an Ethernet port, or an adapter, and one Ethernet cable between them. A Gigabit link (1000baseT) is recommended.

## Connecting the two computers with a cable

The client finds the server through Bonjour (`_imacmonitor._tcp`) and connects to TCP port 54321, so any addresses on the same link work. When the server is reachable both by cable and by Wi-Fi, the client uses the cable. With no cable it uses Wi-Fi, where motion is less smooth; this needs **Allow Wi-Fi connections** in the server menu. Fixed addresses make the link ready at every power-on, without waiting for automatic addressing.

1. Connect one Ethernet cable directly between the two computers. No router or switch is needed. Keep Wi-Fi on if the computers need internet access.
2. On the Mac (server):
   - System Settings → Network → Ethernet → Details… → TCP/IP.
   - Configure IPv4: **Manually**.
   - IP address `10.0.0.1`, subnet mask `255.255.255.0`, router empty.
   - Apply.
3. On the iMac (client):
   - System Preferences → Network → select the Ethernet service.
   - Configure IPv4: **Manually**.
   - IP address `10.0.0.2`, subnet mask `255.255.255.0`, router empty.
   - Apply.
4. In Terminal on the Mac, check the link:
   ```
   ping -c 3 10.0.0.2
   ifconfig en0 | grep media
   ```
   The replies must arrive, and the media line shows `1000baseT <full-duplex>` on a Gigabit link. If the Ethernet service is not `en0`, check the interface name in System Settings → Network.
5. On macOS 12 the same panels are in System Preferences instead of System Settings. Leave the router field empty on both sides, and keep Wi-Fi above Ethernet in the service order (System Settings → Network → ⋯ → Set Service Order), so internet traffic keeps using Wi-Fi.

## Installing from the release files

### Server (Mac)

1. Download `RemoteMonitorServer-macOS12.3.zip` and unzip it.
2. Move `RemoteMonitorServer.app` to `~/Applications` or `/Applications`.
3. The app is not notarized. Allow it with **Open Anyway** as in the quick start, or remove the download quarantine flag in Terminal (use the folder where the app is):
   ```
   xattr -dr com.apple.quarantine ~/Applications/RemoteMonitorServer.app
   ```
4. Open the app. A monitor icon appears in the menu bar and the setup window opens.
5. In the setup window click **Open Settings...**, turn on RemoteMonitorServer in the Screen Recording list, then click **Restart App**.
6. Tick **Start at login** in the setup window or in the menu.

A virtual display needs no physical monitor, but a Mac with no monitor attached can stop updating it after a stream restart. A screen or an HDMI dummy plug on the Mac avoids this.

### Client (iMac)

1. Download `RemoteMonitorClient-macOS10.13.zip` (from another computer, a USB stick, or the `package-client.sh` HTTP server below) and unzip it.
2. Move `RemoteMonitorClient.app` to `/Applications`.
3. Open it with right-click → Open (first launch only). The iMac shows black until the server connects.
4. System Preferences → Users & Groups → Login Items: add `RemoteMonitorClient`.
5. Optional, to have the iMac show the picture by itself at power-on: System Preferences → Users & Groups → Login Options → Automatic login (this needs FileVault off on the iMac).

To quit the client, connect a keyboard to the iMac and press Cmd+Q (Windows+Q on a PC keyboard).

## Using it

On the Mac, System Settings → Displays shows a second display (1920x1080). Arrange it like any other monitor; the iMac shows it.

Server menu-bar items (settings are stored per user; the text at the bottom of each menu explains the highlighted item):

| Item | Meaning |
|---|---|
| Status line | Waiting for iMac / iMac connected (WxH) / Streaming disabled |
| Streaming enabled | Starts and stops the stream. When it is off, the iMac screen goes black and then turns off. **⌃⌥⌘M** turns it back on. In standby the stream is suspended and resumes on wake |
| Control iMac (**⌃⌥⌘I**) | Shows the iMac's own desktop and sends it the mouse and keyboard of the Mac. **⌃⌥⌘I** goes back. See [Control the iMac](#control-the-imac) |
| Turn off monitor | Turns the iMac screen off after a few seconds while the Mac keeps working. A key press or mouse movement on the Mac, or **⌃⌥⌘M**, turns it back on |
| Picture ▸ Video quality (bitrate) | 10, 20, 35, 50 or 80 Mbit/s |
| Picture ▸ Frame rate | 30 or 60 fps |
| Picture ▸ Codec | H.264 (default), H.265 or H.265 10-bit. The iMac reconnects, with a black screen for a few seconds. A change must be confirmed within 30 seconds, otherwise the previous codec comes back. Old iMacs decode H.265 in software |
| Picture ▸ Show mouse cursor | Draws the pointer in the stream |
| Picture ▸ Even frame pacing | Sends frames at regular intervals (smoother motion) |
| Picture ▸ Sharpen still picture | Resends a sharper frame after the picture stops changing |
| Picture ▸ Full color range | Full-range YCbCr capture |
| Picture ▸ Dither 10-bit on iMac | On by default. Used with H.265 10-bit: the client reduces the picture to 8 bits with dithering, needed by iMacs that cannot show 10-bit pictures. Turning it off must be confirmed within 30 seconds |
| Connection ▸ Pair with iMac... | Pairs the two computers with a code shown on the iMac |
| Connection ▸ Allow Wi-Fi connections | Off by default: only clients on the wired network are accepted |
| Connection ▸ Port… | TCP port (default 54321) |
| General ▸ Start at login | Installs or removes the LaunchAgent `local.remotemonitor.server` |
| General ▸ iMac screen off after… | Seconds without a stream before the iMac turns its screen off |
| General ▸ Setup... | Opens the setup window: Screen Recording permission, start at login, iMac connection |
| Troubleshooting ▸ Restart stream | Restarts capture and encoder |
| Troubleshooting ▸ Detailed log | Off by default: also writes the streaming statistics to the log every 5 seconds |
| Troubleshooting ▸ Open log | Opens `~/Library/Logs/RemoteMonitorServer.log` (above 5 MB it is moved to `RemoteMonitorServer.old.log`) |
| Quit Remote Monitor Server | Quits the app (the LaunchAgent does not restart it) |

Banding on translucent areas comes from 8-bit video (H.264 and H.265). H.265 10-bit keeps more levels in soft shades, and the client reduces them to 8 bits with dithering (**Dither 10-bit on iMac**). On old iMacs this reduces the bands only in part and adds a little delay. With dithering off the client shows real 10-bit pictures: macOS 10.13 cannot show them (the picture freezes until the previous setting comes back), and this mode has not been tested on an iMac that supports them. Turning on System Settings → Accessibility → Display → **Reduce transparency** on the Mac removes it.

## Control the iMac

The mouse and keyboard of the Mac can be used on the iMac's own macOS, without attaching others to it.

1. Choose **Connection → Pair with iMac...** and type the code that appears at the top of the iMac screen. This is done once.
2. Press **⌃⌥⌘I**. The first time, allow `RemoteMonitorServer` in System Settings → Privacy & Security → Accessibility. If the iMac asks for the same permission for `RemoteMonitorClient`, allow it there too.
3. The iMac shows its desktop. Press **⌃⌥⌘I** again to go back to the Mac.

Volume and brightness keys and multi-finger gestures stay on the Mac. The iMac login screen cannot be controlled, because the client starts after login. When a password field is active on the Mac, macOS hides the keyboard from other apps and the control ends.

## Building from source

Requirements: Xcode Command Line Tools (`xcode-select --install`) on an Apple silicon Mac with a recent macOS.

| Script | What it does |
|---|---|
| `build.sh` | Builds `build/RemoteMonitorServer.app` (universal arm64 + x86_64, macOS 12.3 target) and `build/RemoteMonitorClient.app` (x86_64, macOS 10.13 target) |
| `dist.sh` | Builds both with an ad-hoc signature and writes the release zips to `dist/` |
| `update-server.sh` | Builds, installs the server in `~/Applications` and restarts its LaunchAgent |
| `install-server-agent.sh` | Writes and loads the LaunchAgent `~/Library/LaunchAgents/local.remotemonitor.server.plist` |
| `package-client.sh` | Builds the client, zips it and serves it on `http://<address of the Mac>:8000/` for download from the iMac |
| `make-signing-cert.sh` | Creates the local code-signing certificate "RemoteMonitor Local" |

Run the scripts with `bash script.sh`.

`make-signing-cert.sh` is run once. `build.sh` then signs the server with that certificate, so macOS keeps the Screen Recording permission across rebuilds. Without the certificate the server is signed ad hoc and the permission is asked again after each build; reset it with:

```
tccutil reset ScreenCapture local.remotemonitor.server
```

Source layout:

- `Server/main.swift`, `Server/CGVirtualDisplayPrivate.h`: server and the private display API declarations.
- `Server/RemoteInput.swift`: control of the iMac: encryption, pairing key, mouse and keyboard capture.
- `Client/main.m`: client (Objective-C, AVSampleBufferDisplayLayer).
- `Shared/Protocol.swift`: wire format.

## Protocol

TCP, one message = 1 byte type + 4 bytes big-endian length + payload.

| Type | Value | Direction | Payload |
|---|---|---|---|
| hello | 1 | client → server | width, height, capabilities (3 × u32; bit 0 H.265, bit 1 control) |
| params | 2 | server → client | H.264 SPS/PPS |
| frame | 3 | server → client | flag byte + AVCC access unit |
| requestKey | 4 | client → server | none |
| stats | 5 | client → server | 12 × u32 |
| config | 7 | server → client | u32 seconds before the iMac screen turns off, u32 options (bit 0: show 10-bit pictures without dithering) |
| paramsHEVC | 8 | server → client | H.265 VPS/SPS/PPS |
| pairRequest | 9 | server → client | none |
| pairSalt | 10 | client → server | 16-byte salt |
| controlOpen | 11 | server → client | 16-byte nonce |
| controlAccept | 12 | client → server | 16-byte nonce, 32-byte proof |
| controlInput | 13 | server → client | 48-byte encrypted event, 32-byte HMAC |
| controlRefused | 14 | client → server | none |
| pairEnd | 15 | server → client | none |

## Security

The picture is not encrypted and there is no password for it. By default the server accepts only clients on the subnet of a wired interface; when the Ethernet port is connected to a router or switch, this includes every device on that network. With **Allow Wi-Fi connections** on, it accepts any client that can reach its TCP port. Connect the two computers directly with the cable, or use networks you trust.

Mouse and keyboard events sent to the iMac are encrypted and authenticated (AES-256-CTR and HMAC-SHA256, new keys each time the control starts), and the iMac accepts them only from the paired Mac. The pairing key comes from a random 12-character code (PBKDF2-HMAC-SHA256) that is never sent over the network. Each computer stores the key in `~/Library/Application Support/RemoteMonitor/pairing.key`, readable only by the user; delete the file on the iMac to revoke the pairing.

## Troubleshooting

- **Motion is jerky**: check which network carries the stream with `netstat -an | grep 54321` on the Mac. The `ESTABLISHED` line must show the cable addresses (`10.0.0.x`). If it shows the Wi-Fi addresses, check the cable, then quit and reopen the client.

- **iMac stays black**: check the menu status line, the cable, the addresses (`ping`), and that both apps are running. The log is in `~/Library/Logs/RemoteMonitorServer.log`.
- **Log shows error -3801 (TCC denied)**: the Screen Recording permission is missing; grant it and restart the server.
- **"Address already in use" in the log**: another server instance is running. Run `pgrep -fl RemoteMonitorServer` and keep a single process.
- **Restart the server service**: `launchctl kickstart -k gui/$(id -u)/local.remotemonitor.server`
- **Stream freezes on a Mac without a monitor**: attach a monitor or an HDMI dummy plug.

## License

MIT, see [LICENSE](LICENSE).
