import Cocoa
import Network
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import SystemConfiguration
import Carbon.HIToolbox

// RemoteMonitorServer
// Runs on the Mac mini. Creates a virtual display, captures it, encodes it as H.264
// and streams it over TCP to the client running on the iMac.
// Keyboard and mouse stay attached to the Mac mini; the iMac only shows the picture.

// MARK: - Logging

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    let line = "\(f.string(from: Date())) \(s)\n"
    logLock.lock()
    defer { logLock.unlock() }
    rotateLogIfNeeded()
    FileHandle.standardError.write(line.data(using: .utf8)!)
}

private let logLock = NSLock()
private let kMaxLogBytes = 5_000_000

// When the log file passes 5 MB it is copied to RemoteMonitorServer.old.log (replacing the previous copy) and emptied.
// Does nothing when stderr is not the log file (server started from Terminal).
private func rotateLogIfNeeded() {
    let path = NSHomeDirectory() + "/Library/Logs/RemoteMonitorServer.log"
    let oldPath = NSHomeDirectory() + "/Library/Logs/RemoteMonitorServer.old.log"
    var opened = stat()
    var named = stat()
    guard fstat(STDERR_FILENO, &opened) == 0, opened.st_size > kMaxLogBytes,
          lstat(path, &named) == 0, opened.st_ino == named.st_ino, opened.st_dev == named.st_dev else { return }
    try? FileManager.default.removeItem(atPath: oldPath)
    try? FileManager.default.copyItem(atPath: path, toPath: oldPath)
    ftruncate(STDERR_FILENO, 0)
    lseek(STDERR_FILENO, 0, SEEK_SET)
}

// MARK: - Network path

// True when the address is on the subnet of an active local interface that is not Wi-Fi (the cable).
func isOnCable(_ endpoint: NWEndpoint) -> Bool {
    guard case let .hostPort(host, _) = endpoint else { return false }
    let ip: IPv4Address
    switch host {
    case .ipv4(let v4):
        ip = v4
    case .ipv6(let v6):
        guard let v4 = v6.asIPv4 else { return false }
        ip = v4
    default:
        return false
    }
    let remote = ip.rawValue.u32(at: 0)

    guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return false }
    var wifi = Set<String>()
    for itf in all {
        if let type = SCNetworkInterfaceGetInterfaceType(itf), let name = SCNetworkInterfaceGetBSDName(itf),
           (type as String) == (kSCNetworkInterfaceTypeIEEE80211 as String) {
            wifi.insert(name as String)
        }
    }

    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return false }
    defer { freeifaddrs(list) }
    var next = list
    while let entry = next {
        let a = entry.pointee
        next = a.ifa_next
        guard let addr = a.ifa_addr, let mask = a.ifa_netmask, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
        let flags = Int32(bitPattern: a.ifa_flags)
        guard flags & IFF_RUNNING != 0, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
              !wifi.contains(String(cString: a.ifa_name)) else { continue }
        let local = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        if bits != 0, local & bits == remote & bits { return true }
    }
    return false
}

// MARK: - Status shown in the menu bar

// Video format of the stream; the raw value is stored in the settings.
enum Codec: Int, CaseIterable {
    case h264 = 0, hevc, hevc10

    var name: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "H.265"
        case .hevc10: return "H.265 10-bit"
        }
    }
}

struct Status {
    var enabled = true
    var streaming = false
    var width = 0
    var height = 0
    var codec = Codec.h264    // in use
    var canHEVC = false       // the client can decode H.265
    var canHEVC10 = false     // the client can show H.265 10-bit
    var canControl = false    // the client can be controlled with this mouse and keyboard
}

// What the menu has to tell the user about the control of the iMac.
enum ControlNotice {
    case notConnected, clientTooOld, notPaired, enterCode(Data), wrongCode, paired
    case noPermission, secureInput, noAnswer, saveFailed
}

// MARK: - Configuration (command-line arguments)

// Usage: RemoteMonitorServer [--port N] [--size WxH] [--bitrate BPS]
struct Config {
    var port: UInt16 = kDefaultPort
    var width = 1920
    var height = 1080
    var bitrate = 50_000_000

    static func parse() -> Config {
        var c = Config()
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--port":
                if let v = it.next(), let p = UInt16(v) { c.port = p }
            case "--size":
                if let v = it.next() {
                    let p = v.split(separator: "x").compactMap { Int($0) }
                    if p.count == 2 { c.width = p[0]; c.height = p[1] }
                }
            case "--bitrate":
                if let v = it.next(), let b = Int(v) { c.bitrate = b }
            default:
                break
            }
        }
        return c
    }
}

// MARK: - Virtual display

final class VirtualScreen {
    private var display: CGVirtualDisplay?
    private(set) var width = 0
    private(set) var height = 0

    var displayID: CGDirectDisplayID { display?.displayID ?? 0 }

    // Must be called on the main thread. Replaces any existing virtual display.
    func create(width w: Int, height h: Int) -> Bool {
        display = nil

        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue.main
        desc.name = "Remote Monitor"
        desc.maxPixelsWide = UInt32(w)
        desc.maxPixelsHigh = UInt32(h)
        // Physical size for roughly 110 pixels per inch.
        desc.sizeInMillimeters = CGSize(width: 25.4 * Double(w) / 110.0,
                                        height: 25.4 * Double(h) / 110.0)
        desc.productID = 0x4D4F
        desc.vendorID = 0x5254
        // A different serial per size keeps macOS from reusing cached modes.
        desc.serialNum = UInt32(truncatingIfNeeded: w &* 7919 &+ h)

        let d = CGVirtualDisplay(descriptor: desc)
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(w), height: UInt32(h), refreshRate: 60)]
        guard d.apply(settings) else {
            log("CGVirtualDisplay applySettings failed")
            return false
        }
        display = d
        width = w
        height = h
        log("virtual display \(w)x\(h) created, id \(d.displayID)")
        return true
    }
}

// Run a block on the main thread, waiting for it (safe if already on the main thread).
func onMain<T>(_ body: () -> T) -> T {
    if Thread.isMainThread { return body() }
    return DispatchQueue.main.sync(execute: body)
}

// MARK: - Server

final class Server: NSObject, SCStreamOutput, SCStreamDelegate {
    let q = DispatchQueue(label: "monitor.server")
    let cfg: Config
    let screen = VirtualScreen()

    var listener: NWListener?
    var conn: NWConnection?
    var stream: SCStream?
    var session: VTCompressionSession?
    var lastBuffer: CVPixelBuffer?
    var forceKey = false
    var inflight = 0
    var generation = 0

    // Settings changeable from the menu bar (read and written on q).
    var bitrate: Int
    var fps: Int
    var showCursor: Bool
    var sleepAfter: Int                       // seconds without a server after which the iMac turns its screen off
    var dither: Bool                          // the client reduces 10-bit pictures to 8 bits with dithering
    var fullRange: Bool                       // capture with levels 0-255 instead of 16-235
    var refine: Bool                          // resend a still picture a few times so the encoder improves its quality
    var refineStep = 0
    var lastRefineAt = 0.0
    var refineTimer: DispatchSourceTimer?
    var pacing: Bool                          // send frames on a fixed clock instead of as they are captured
    var pacingTimer: DispatchSourceTimer?
    var frameIsNew = false
    var enabled = true
    var asleep = false                        // the Mac is in standby; independent from "enabled"
    var monitorOff = false                    // "Turn off monitor" was used; cleared by the next key press or mouse use
    var allowWiFi: Bool                       // accept clients that are not on the cable
    var detailedLog: Bool                     // also log the statistics, every 5 seconds
    var lastRefused = ""
    var streaming = false
    var clientW = 0
    var clientH = 0
    var onStatus: ((Status) -> Void)?

    var codec: Codec                          // chosen in the menu
    var clientCaps: UInt32 = 0
    // The chosen codec, or the best one below it that the client can show.
    var activeCodec: Codec {
        if clientCaps & kCapHEVC == 0 { return .h264 }
        return codec == .hevc10 && clientCaps & kCapHEVC10 == 0 ? .hevc : codec
    }

    // Control of the iMac (all on q).
    enum ControlState { case off, opening, active }
    var control = ControlState.off
    var onControl: ((ControlNotice) -> Void)?
    var inputTap: InputTap?
    var pairKey = PairingStore.load()
    var trialKey: Data?                       // key from the code just typed, not yet confirmed
    var pairingAsked = false
    var controlNonce = Data()
    var encKey = Data()
    var macKey = Data()
    var controlSeq: UInt64 = 0
    var secureTimer: DispatchSourceTimer?

    // Frame statistics, collected while streaming and logged every 5 seconds with "Detailed log" (all on q).
    var statCaptured = 0
    var statSent = 0
    var statSkipped = 0
    var statBytes = 0
    var statMaxInflight = 0
    var statMaxCaptureGap = 0.0   // longest time between two captured frames (ms)
    var statMaxEncode = 0.0       // longest time from submitting a frame to the encoder until it is done (ms)
    var statMaxSend = 0.0         // longest time from handing a frame to the network until it is sent (ms)
    var statMaxSendGap = 0.0      // longest time between two consecutive frames handed to the network (ms)
    var statTiny = 0              // frames smaller than 500 bytes: the picture did not change
    var lastSendAt = 0.0          // time of the previous frame handed to the network (ms)
    var lastCaptureAt = 0.0
    var statTimer: DispatchSourceTimer?

    init(cfg: Config) {
        self.cfg = cfg
        let ud = UserDefaults.standard
        let mbit = ud.integer(forKey: "bitrateMbit")
        bitrate = mbit > 0 ? mbit * 1_000_000 : cfg.bitrate
        let f = ud.integer(forKey: "fps")
        fps = (f == 30 || f == 60) ? f : 60
        showCursor = (ud.object(forKey: "showCursor") as? Bool) ?? true
        pacing = ud.bool(forKey: "pacing")
        refine = (ud.object(forKey: "refine") as? Bool) ?? true
        fullRange = (ud.object(forKey: "fullRange") as? Bool) ?? true
        dither = (ud.object(forKey: "dither") as? Bool) ?? true
        allowWiFi = ud.bool(forKey: "allowWiFi")
        detailedLog = ud.bool(forKey: "detailedLog")
        codec = Codec(rawValue: ud.integer(forKey: "codec")) ?? .h264
        let sa = ud.integer(forKey: "sleepAfter")
        sleepAfter = sa >= 5 ? sa : 30
        super.init()
    }

    // MARK: menu bar support (call on q)

    func notify() {
        let st = Status(enabled: enabled, streaming: streaming, width: clientW, height: clientH, codec: activeCodec,
                        canHEVC: clientCaps & kCapHEVC != 0, canHEVC10: clientCaps & kCapHEVC10 != 0,
                        canControl: clientCaps & kCapControl != 0)
        DispatchQueue.main.async { [weak self] in self?.onStatus?(st) }
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        log(on ? "streaming enabled" : "streaming disabled")
        updateListener()
        notify()
    }

    // The port is open only while a client is wanted. It is closed, instead of refusing clients,
    // because the iMac can wake its screen on every connection.
    var wantsClient: Bool { enabled && !asleep && !monitorOff }

    func updateListener() {
        if wantsClient {
            if listener == nil { startListener() }
        } else {
            listener?.cancel()
            listener = nil
            dropClient()
        }
    }

    // Standby: close the stream so the iMac turns its screen off, open it again on wake.
    func setAsleep(_ on: Bool) {
        guard asleep != on else { return }
        asleep = on
        log(on ? "Mac going to standby, streaming suspended" : "Mac awake, streaming resumed")
        updateListener()
    }

    // "Turn off monitor": tell the iMac to turn its screen off quickly, then close the stream.
    func turnMonitorOff() {
        monitorOff = true
        log("monitor off")
        guard let c = conn else { updateListener(); return }
        var d = Data()
        d.appendU32(5)   // shortest delay the client accepts; the normal value is sent again on reconnect
        c.send(content: makeMessage(.config, d), completion: .contentProcessed { [weak self] _ in
            self?.q.async { self?.updateListener() }
        })
        // Close the stream even if the message cannot be delivered.
        q.asyncAfter(deadline: .now() + 1) { [weak self] in self?.updateListener() }
    }

    func turnMonitorOn() {
        guard monitorOff else { return }
        monitorOff = false
        log("monitor on")
        updateListener()
    }

    // Applies changed bitrate, frame rate or cursor setting to a running stream.
    func restartPipeline() {
        guard conn != nil, clientW > 0 else { return }
        startPipeline(clientW, clientH)
    }

    // MARK: start

    func start() {
        // Keep a virtual screen alive from the start so the Mac always has a display.
        let ud = UserDefaults.standard
        var w = ud.integer(forKey: "width")
        var h = ud.integer(forKey: "height")
        if w < 640 || h < 480 { w = cfg.width; h = cfg.height }
        _ = onMain { screen.create(width: w, height: h) }

        q.async { self.updateListener() }
        startStatTimer()
        startRefineTimer()
    }

    // When the picture stops changing, the encoder keeps the quality of the last moving frame.
    // After 150 ms of stillness the same frame is sent again (first as a keyframe) so it gets sharper.
    func startRefineTimer() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self = self, self.streaming, self.session != nil,
                  let pb = self.lastBuffer, self.lastCaptureAt > 0 else { return }
            guard self.refine else { return }
            let now = CFAbsoluteTimeGetCurrent() * 1000
            guard now - self.lastCaptureAt >= 150, self.refineStep < 4, now - self.lastRefineAt >= 100 else { return }
            self.refineStep += 1
            self.lastRefineAt = now
            if self.refineStep == 1 { self.forceKey = true }
            self.encode(pb)
        }
        t.resume()
        refineTimer = t
    }

    func startStatTimer() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            if self.streaming && self.detailedLog {
                let secs = 5.0
                log(String(format: "stats: captured %.1f/s, sent %.1f/s, skipped %.1f/s, %.1f Mbit/s, max inflight %d, longest capture gap %.0f ms, slowest encode %.0f ms, slowest send %.0f ms, longest send gap %.0f ms, unchanged frames %.1f/s",
                           Double(self.statCaptured) / secs, Double(self.statSent) / secs,
                           Double(self.statSkipped) / secs, Double(self.statBytes) * 8 / secs / 1e6,
                           self.statMaxInflight, self.statMaxCaptureGap, self.statMaxEncode, self.statMaxSend, self.statMaxSendGap, Double(self.statTiny) / secs))
            }
            self.statCaptured = 0
            self.statSent = 0
            self.statSkipped = 0
            self.statBytes = 0
            self.statMaxInflight = 0
            self.statMaxCaptureGap = 0
            self.statMaxEncode = 0
            self.statMaxSend = 0
            self.statMaxSendGap = 0
            self.statTiny = 0
        }
        t.resume()
        statTimer = t
    }

    // TCP port: the value saved from the menu, otherwise the command-line value or the default.
    var listenPort: UInt16 {
        let p = UserDefaults.standard.integer(forKey: "port")
        return (p >= 1024 && p <= 65535) ? UInt16(p) : cfg.port
    }

    func restartListener() {
        listener?.cancel()
        listener = nil
        q.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.updateListener() }
    }

    // Tells the iMac after how many seconds without a server it turns its screen off.
    func sendConfig() {
        guard let c = conn else { return }
        var d = Data()
        d.appendU32(UInt32(sleepAfter))
        d.appendU32(dither ? 0 : 1)
        c.send(content: makeMessage(.config, d), completion: .contentProcessed { _ in })
    }

    func startListener() {
        do {
            let params = NWParameters.tcp
            if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcp.noDelay = true
            }
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: listenPort)!)
            l.service = NWListener.Service(name: "iMacMonitor", type: kServiceType)
            l.newConnectionHandler = { [weak self] c in
                self?.q.async { self?.accept(c) }
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                log("listener: \(state)")
                // For example the port is still in use: try again.
                if case .failed = state, let self = self, let l = l, l === self.listener {
                    l.cancel()
                    self.listener = nil
                    self.retryListener()
                }
            }
            l.start(queue: q)
            listener = l
        } catch {
            log("listener failed: \(error)")
            retryListener()
        }
    }

    func retryListener() {
        q.asyncAfter(deadline: .now() + 2) { [weak self] in self?.updateListener() }
    }

    // MARK: connection handling (all on q)

    func accept(_ c: NWConnection) {
        guard wantsClient else { c.cancel(); return }
        guard allowWiFi || isOnCable(c.endpoint) else {
            // Logged once per address: the client tries again every few seconds.
            var from = "\(c.endpoint)"
            if case let .hostPort(host, _) = c.endpoint { from = "\(host)" }
            if from != lastRefused { log("client \(from) refused, not on the cable") }
            lastRefused = from
            c.cancel()
            return
        }
        lastRefused = ""
        log("client connecting from \(c.endpoint)")
        dropClient()
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .failed, .cancelled:
                self.q.async { if c === self.conn { self.dropClient() } }
            default:
                break
            }
        }
        c.start(queue: q)
        readMessage(c)
    }

    func dropClient() {
        stopInputCapture()
        trialKey = nil
        pairingAsked = false
        clientCaps = 0
        if let c = conn {
            conn = nil
            c.cancel()
            log("client dropped")
        }
        stopPipeline()
        streaming = false
        clientW = 0
        clientH = 0
        notify()
    }

    func readMessage(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, _, error in
            guard let self = self, c === self.conn else { return }
            guard let data = data, data.count == 5, error == nil else { self.dropClient(); return }
            let type = data[data.startIndex]
            let len = Int(data.u32(at: 1))
            guard len < 1_000_000 else { self.dropClient(); return }
            if len == 0 {
                self.handle(type, Data())
                self.readMessage(c)
                return
            }
            c.receive(minimumIncompleteLength: len, maximumLength: len) { payload, _, _, err in
                guard c === self.conn else { return }
                guard let payload = payload, payload.count == len, err == nil else { self.dropClient(); return }
                self.handle(type, payload)
                self.readMessage(c)
            }
        }
    }

    func handle(_ type: UInt8, _ payload: Data) {
        switch MsgType(rawValue: type) {
        case .hello:
            guard payload.count >= 8 else { return }
            let w = Int(payload.u32(at: 0)) & ~1
            let h = Int(payload.u32(at: 4)) & ~1
            guard w >= 640, h >= 480, w <= 7680, h <= 4320 else { dropClient(); return }
            log("hello \(w)x\(h)")
            clientCaps = payload.count >= 12 ? payload.u32(at: 8) : 0
            sendConfig()
            clientW = w
            clientH = h
            startPipeline(w, h)
        case .requestKey:
            forceKey = true
            if let pb = lastBuffer { encode(pb) }
        case .stats:
            guard detailedLog, payload.count >= 32 else { return }
            func v(_ i: Int) -> Double { Double(payload.u32(at: i * 4)) }
            log(String(format: "client stats: received %.1f/s, longest gap %.0f ms, process CPU %.0f%%, system CPU %.0f%%, handling %.1f ms/frame, keyframe requests %.0f, load %.2f, slowest frame handling %.1f ms",
                       v(0) / 5.0, v(1), v(2) / 10.0, v(4) / 10.0, v(3) / 100.0, v(5), v(6) / 100.0, v(7) / 10.0))
            // Decoder measurements (newer clients send 12 values instead of 8).
            if payload.count >= 48 {
                let kinds = ["unknown", "software", "hardware"]
                let hw = min(Int(v(11)), 2)
                log(String(format: "client decoder: %@, pictures out %.1f/s, longest gap between pictures %.0f ms, slowest decode %.1f ms",
                           kinds[hw], v(8) / 5.0, v(9), v(10) / 10.0))
            }
        case .pairSalt:
            guard pairingAsked, payload.count == 16 else { return }
            pairingAsked = false
            tell(.enterCode(Data(payload)))
        case .controlAccept:
            controlAccepted(payload)
        case .controlRefused:
            guard control != .off else { return }
            stopInputCapture()
            tell(trialKey == nil ? .notPaired : .wrongCode)
            trialKey = nil
        default:
            break
        }
    }

    // MARK: control of the iMac (all on q)

    func tell(_ n: ControlNotice) {
        DispatchQueue.main.async { [weak self] in self?.onControl?(n) }
    }

    func sendToClient(_ type: MsgType, _ payload: Data = Data()) {
        conn?.send(content: makeMessage(type, payload), completion: .contentProcessed { _ in })
    }

    func toggleControl() {
        if control != .off { endControl(); return }
        guard conn != nil, streaming else { tell(.notConnected); return }
        guard clientCaps & kCapControl != 0 else { tell(.clientTooOld); return }
        guard pairKey != nil else { tell(.notPaired); return }
        guard AXIsProcessTrusted() else { tell(.noPermission); return }
        guard !IsSecureEventInputEnabled() else { tell(.secureInput); return }
        openControl()
    }

    func requestPairing() {
        guard conn != nil, streaming else { tell(.notConnected); return }
        guard clientCaps & kCapControl != 0 else { tell(.clientTooOld); return }
        guard control == .off else { return }
        pairingAsked = true
        sendToClient(.pairRequest)
    }

    func submitCode(_ code: String, salt: Data) {
        guard control == .off, conn != nil else { tell(.notConnected); return }
        guard let key = ControlCrypto.deriveKey(code: code, salt: salt) else { tell(.wrongCode); return }
        trialKey = key
        openControl()
    }

    private func openControl() {
        control = .opening
        controlNonce = ControlCrypto.randomBytes(16)
        sendToClient(.controlOpen, controlNonce)
        let nonce = controlNonce
        q.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self, self.control == .opening, self.controlNonce == nonce else { return }
            self.control = .off
            self.trialKey = nil
            self.tell(.noAnswer)
        }
    }

    // The client proves that it has the key before any input is sent to it.
    private func controlAccepted(_ payload: Data) {
        guard control == .opening, payload.count == 48, let key = trialKey ?? pairKey else { return }
        let nonces = [controlNonce, Data(payload.prefix(16))]
        let expected = ControlCrypto.hmac(key, [ControlCrypto.label("client")] + nonces)
        let trying = trialKey != nil
        trialKey = nil
        control = .off
        guard ControlCrypto.equal(expected, Data(payload.suffix(32))) else {
            log("control refused: the keys do not match")
            sendToClient(.pairEnd)
            tell(trying ? .wrongCode : .notPaired)
            return
        }
        encKey = ControlCrypto.hmac(key, [ControlCrypto.label("enc")] + nonces)
        macKey = ControlCrypto.hmac(key, [ControlCrypto.label("mac")] + nonces)
        controlSeq = 0
        if trying {
            guard PairingStore.save(key) else { sendToClient(.pairEnd); tell(.saveFailed); return }
            pairKey = key
            sendInput(InputEvent(.paired))
            log("paired with the iMac")
            tell(.paired)
            return
        }

        let tap = InputTap(onEvent: { [weak self] ev in
            self?.q.async { if self?.control == .active { self?.sendInput(ev) } }
        }, onExit: { [weak self] in
            self?.q.async { self?.endControl() }
        })
        guard tap.start() else { tell(.noPermission); return }
        inputTap = tap
        control = .active
        sendInput(InputEvent(.start))
        log("mouse and keyboard control the iMac")

        // A password field on this Mac hides the keyboard from the capture: give the input back.
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.3, repeating: 0.3)
        t.setEventHandler { [weak self] in
            guard let self = self, self.control == .active, IsSecureEventInputEnabled() else { return }
            self.endControl()
            self.tell(.secureInput)
        }
        t.resume()
        secureTimer = t
    }

    private func sendInput(_ ev: InputEvent) {
        guard let sealed = ControlCrypto.encrypt(ev.encoded(), key: encKey, seq: controlSeq) else { return }
        var number = Data()
        number.appendU32(UInt32(truncatingIfNeeded: controlSeq >> 32))
        number.appendU32(UInt32(truncatingIfNeeded: controlSeq))
        controlSeq += 1
        sendToClient(.controlInput, sealed + ControlCrypto.hmac(macKey, [number, sealed]))
    }

    func endControl() {
        guard control != .off else { return }
        let wasActive = control == .active
        if wasActive { sendInput(InputEvent(.stop)) }
        stopInputCapture()
        // Show the current picture at once.
        if wasActive, let pb = lastBuffer {
            forceKey = true
            encode(pb)
        }
    }

    // Gives mouse and keyboard back to this Mac.
    private func stopInputCapture() {
        secureTimer?.cancel()
        secureTimer = nil
        inputTap?.stop()
        inputTap = nil
        if control == .active { log("mouse and keyboard back to this Mac") }
        control = .off
    }

    func setCodec(_ c: Codec) {
        codec = c
        log("codec \(c.name)")
        // The client reconnects within a few seconds and starts with a new decoder: changing codec
        // on an open connection can leave its picture frozen.
        dropClient()
    }

    // MARK: capture + encode pipeline

    func startPipeline(_ w: Int, _ h: Int) {
        stopPipeline()
        generation += 1
        let gen = generation

        if screen.width != w || screen.height != h {
            let ok = onMain { screen.create(width: w, height: h) }
            guard ok else { dropClient(); return }
            UserDefaults.standard.set(w, forKey: "width")
            UserDefaults.standard.set(h, forKey: "height")
        }
        beginCapture(w, h, gen, attempt: 0)
    }

    // The new virtual display needs a moment before ScreenCaptureKit lists it.
    func beginCapture(_ w: Int, _ h: Int, _ gen: Int, attempt: Int) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self = self else { return }
            self.q.async {
                guard gen == self.generation, self.conn != nil else { return }
                let id = self.screen.displayID
                guard let content = content, let disp = content.displays.first(where: { $0.displayID == id }) else {
                    if attempt < 25 {
                        self.q.asyncAfter(deadline: .now() + 0.4) { self.beginCapture(w, h, gen, attempt: attempt + 1) }
                    } else {
                        log("virtual display not visible to ScreenCaptureKit (\(String(describing: error)))")
                        self.dropClient()
                    }
                    return
                }
                self.startStream(disp, w, h, gen)
            }
        }
    }

    func startStream(_ disp: SCDisplay, _ w: Int, _ h: Int, _ gen: Int) {
        var ready = createEncoder(w, h)
        while !ready, activeCodec != .h264, let simpler = Codec(rawValue: codec.rawValue - 1) {
            log("\(codec.name) encoder not available, using \(simpler.name)")
            codec = simpler
            notify()
            ready = createEncoder(w, h)
        }
        guard ready else { log("encoder creation failed"); dropClient(); return }

        let filter = SCContentFilter(display: disp, excludingWindows: [])
        let sc = SCStreamConfiguration()
        sc.width = w
        sc.height = h
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        if activeCodec == .hevc10 {
            sc.pixelFormat = kCVPixelFormatType_ARGB2101010LEPacked   // the encoder converts it to 10-bit YCbCr
        } else {
            sc.pixelFormat = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        sc.queueDepth = 3
        sc.showsCursor = showCursor
        sc.colorSpaceName = CGColorSpace.sRGB
        sc.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2

        let s = SCStream(filter: filter, configuration: sc, delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        } catch {
            log("addStreamOutput failed: \(error)")
            dropClient()
            return
        }
        stream = s
        forceKey = true
        startPacing()
        s.startCapture { [weak self] err in
            if let err = err {
                log("startCapture failed: \(err)")
                self?.q.async { if gen == self?.generation { self?.dropClient() } }
            } else {
                log("capture started")
                self?.q.async {
                    guard gen == self?.generation else { return }
                    self?.streaming = true
                    self?.notify()
                }
            }
        }
    }

    // Even frame pacing: every 1/fps seconds the newest captured frame (if there is a new one) is encoded and sent.
    func startPacing() {
        pacingTimer?.cancel()
        pacingTimer = nil
        frameIsNew = false
        guard pacing else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / max(1, fps)), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            guard let self = self, self.frameIsNew, let pb = self.lastBuffer else { return }
            self.frameIsNew = false
            self.encode(pb)
        }
        t.resume()
        pacingTimer = t
    }

    func stopPipeline() {
        pacingTimer?.cancel()
        pacingTimer = nil
        frameIsNew = false
        generation += 1
        if let s = stream {
            stream = nil
            s.stopCapture { _ in }
        }
        if let sess = session {
            session = nil
            VTCompressionSessionCompleteFrames(sess, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(sess)
        }
        lastBuffer = nil
        inflight = 0
        lastCaptureAt = 0
    }

    func createEncoder(_ w: Int, _ h: Int) -> Bool {
        let codec = activeCodec
        let type = codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        let profile: CFString
        switch codec {
        case .h264: profile = kVTProfileLevel_H264_High_AutoLevel
        case .hevc: profile = kVTProfileLevel_HEVC_Main_AutoLevel
        case .hevc10: profile = kVTProfileLevel_HEVC_Main10_AutoLevel
        }
        // Low-latency rate control first, then without it when the encoder does not offer it for this codec.
        let lowLatency = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true] as CFDictionary
        var created: VTCompressionSession?
        for spec in [lowLatency, nil] as [CFDictionary?] {
            var s: VTCompressionSession?
            let st = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h),
                                                codecType: type,
                                                encoderSpecification: spec,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            guard st == noErr, let sess = s else { continue }
            let pst = VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
            // Without its profile a 10-bit stream would silently be an 8-bit one.
            if pst != noErr && codec == .hevc10 {
                VTCompressionSessionInvalidate(sess)
                continue
            }
            log("encoder: \(codec.name), low latency \(spec != nil ? "on" : "off")")
            created = sess
            break
        }
        guard let sess = created else { return false }

        func set(_ key: CFString, _ value: CFTypeRef) {
            VTSessionSetProperty(sess, key: key, value: value)
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: 300))
        set(kVTCompressionPropertyKey_Quality, NSNumber(value: 0.9))
        // Declare the colors of the picture (BT.709) so the decoder does not have to guess.
        set(kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(sess)
        session = sess
        return true
    }

    // MARK: SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        // Only frames with status "complete" carry new pixels.
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = arr.first,
              let raw = info[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastBuffer = pb
        statCaptured += 1
        let nowMs = CFAbsoluteTimeGetCurrent() * 1000
        if lastCaptureAt > 0 { statMaxCaptureGap = max(statMaxCaptureGap, nowMs - lastCaptureAt) }
        lastCaptureAt = nowMs
        refineStep = 0
        if pacing {
            frameIsNew = true      // the pacing timer encodes the newest frame
        } else {
            encode(pb)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("stream stopped: \(error)")
        q.async { [weak self] in self?.dropClient() }
    }

    // MARK: encoding

    func encode(_ pb: CVPixelBuffer) {
        // While the iMac is being controlled it shows its own desktop.
        guard let sess = session, conn != nil, control != .active else { return }
        // The link or the client is behind: skip this frame before encoding so references stay valid.
        if inflight >= 3 && !forceKey { statSkipped += 1; return }

        var props: CFDictionary? = nil
        if forceKey {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            forceKey = false
        }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let gen = generation
        let submittedAt = CFAbsoluteTimeGetCurrent() * 1000
        inflight += 1
        statMaxInflight = max(statMaxInflight, inflight)
        let st = VTCompressionSessionEncodeFrame(sess, imageBuffer: pb, presentationTimeStamp: pts,
                                                 duration: .invalid, frameProperties: props,
                                                 infoFlagsOut: nil) { [weak self] status, _, sbuf in
            guard let self = self else { return }
            let doneAt = CFAbsoluteTimeGetCurrent() * 1000
            self.q.async {
                self.statMaxEncode = max(self.statMaxEncode, doneAt - submittedAt)
                self.handleEncoded(status, sbuf, gen)
            }
        }
        if st != noErr {
            inflight = max(0, inflight - 1)
            log("encode failed: \(st)")
        }
    }

    func handleEncoded(_ status: OSStatus, _ sbuf: CMSampleBuffer?, _ gen: Int) {
        guard status == noErr, let sb = sbuf, gen == generation, let c = conn else {
            inflight = max(0, inflight - 1)
            return
        }

        // A frame is a keyframe unless it is flagged as "not sync".
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let a = arr.first, let notSync = a[kCMSampleAttachmentKey_NotSync] as? Bool, notSync {
            isKey = false
        }

        // Keyframes are preceded by the parameter sets.
        if isKey, let fd = CMSampleBufferGetFormatDescription(sb),
           CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_HEVC {
            var pd = Data()
            var complete = true
            for i in 0..<3 {   // VPS, SPS, PPS
                var ptr: UnsafePointer<UInt8>?
                var len = 0
                let r = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                          parameterSetSizeOut: &len, parameterSetCountOut: nil,
                                                                          nalUnitHeaderLengthOut: nil)
                guard r == noErr, let p = ptr else { complete = false; break }
                pd.appendU32(UInt32(len))
                pd.append(UnsafeBufferPointer(start: p, count: len))
            }
            if complete { c.send(content: makeMessage(.paramsHEVC, pd), completion: .contentProcessed { _ in }) }
        } else if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
            var spsPtr: UnsafePointer<UInt8>?
            var spsLen = 0
            var ppsPtr: UnsafePointer<UInt8>?
            var ppsLen = 0
            let r1 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr,
                                                                       parameterSetSizeOut: &spsLen, parameterSetCountOut: nil,
                                                                       nalUnitHeaderLengthOut: nil)
            let r2 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr,
                                                                       parameterSetSizeOut: &ppsLen, parameterSetCountOut: nil,
                                                                       nalUnitHeaderLengthOut: nil)
            if r1 == noErr, r2 == noErr, let sp = spsPtr, let pp = ppsPtr {
                var pd = Data()
                pd.appendU32(UInt32(spsLen))
                pd.append(UnsafeBufferPointer(start: sp, count: spsLen))
                pd.appendU32(UInt32(ppsLen))
                pd.append(UnsafeBufferPointer(start: pp, count: ppsLen))
                c.send(content: makeMessage(.params, pd), completion: .contentProcessed { _ in })
            }
        }

        guard let bb = CMSampleBufferGetDataBuffer(sb) else {
            inflight = max(0, inflight - 1)
            return
        }
        var total = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &total, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let p = ptr else {
            inflight = max(0, inflight - 1)
            return
        }
        var payload = Data(capacity: total + 1)
        payload.append(isKey ? 1 : 0)
        payload.append(UnsafeBufferPointer(start: UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), count: total))

        statSent += 1
        statBytes += total
        if total < 500 { statTiny += 1 }
        let sentAt = CFAbsoluteTimeGetCurrent() * 1000
        if lastSendAt > 0 { statMaxSendGap = max(statMaxSendGap, sentAt - lastSendAt) }
        lastSendAt = sentAt
        c.send(content: makeMessage(.frame, payload), completion: .contentProcessed { [weak self] _ in
            let doneAt = CFAbsoluteTimeGetCurrent() * 1000
            self?.q.async {
                self?.statMaxSend = max(self?.statMaxSend ?? 0, doneAt - sentAt)
                self?.inflight = max(0, (self?.inflight ?? 1) - 1)
            }
        })
    }
}

// MARK: - Menu bar

final class MenuController: NSObject, NSMenuDelegate {
    let server: Server
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let enableItem = NSMenuItem()
    let cursorItem = NSMenuItem()
    let pacingItem = NSMenuItem()
    let refineItem = NSMenuItem()
    let rangeItem = NSMenuItem()
    let ditherItem = NSMenuItem()
    var helpLabels: [ObjectIdentifier: NSTextField] = [:]
    let helpHint = "Point at an item to see what it does."
    let loginItem = NSMenuItem()
    let portItem = NSMenuItem()
    let sleepItem = NSMenuItem()
    let offItem = NSMenuItem()
    let wifiItem = NSMenuItem()
    let detailItem = NSMenuItem()
    let controlItem = NSMenuItem()
    let pairItem = NSMenuItem()
    let codecMenu = NSMenu()
    var controlKeyRef: EventHotKeyRef?
    var hotKeyRef: EventHotKeyRef?
    weak var setup: SetupWindow?
    var wakeTimer: Timer?
    let agentPlist = NSHomeDirectory() + "/Library/LaunchAgents/local.remotemonitor.server.plist"
    let bitrateMenu = NSMenu()
    let fpsMenu = NSMenu()
    let bitrates = [10, 20, 35, 50, 80]
    let rates = [30, 60]

    // State shown in the menu (main thread only).
    var status = Status()
    var enabled = true
    var bitrateMbit: Int
    var fps: Int
    var showCursor: Bool
    var pacing: Bool
    var refine: Bool
    var fullRange: Bool
    var dither: Bool
    var allowWiFi: Bool
    var detailedLog: Bool

    init(server: Server) {
        self.server = server
        bitrateMbit = server.bitrate / 1_000_000
        fps = server.fps
        showCursor = server.showCursor
        pacing = server.pacing
        refine = server.refine
        fullRange = server.fullRange
        dither = server.dither
        allowWiFi = server.allowWiFi
        detailedLog = server.detailedLog
        super.init()

        statusLine.isEnabled = false
        enableItem.title = "Streaming enabled"
        enableItem.action = #selector(toggleEnabled)
        enableItem.target = self
        offItem.title = "Turn off monitor"
        offItem.action = #selector(turnOffMonitor)
        offItem.target = self
        cursorItem.title = "Show mouse cursor"
        cursorItem.action = #selector(toggleCursor)
        cursorItem.target = self
        pacingItem.title = "Even frame pacing"
        pacingItem.action = #selector(togglePacing)
        pacingItem.target = self
        refineItem.title = "Sharpen still picture"
        refineItem.action = #selector(toggleRefine)
        refineItem.target = self
        rangeItem.title = "Full color range"
        rangeItem.action = #selector(toggleRange)
        rangeItem.target = self
        ditherItem.title = "Dither 10-bit on iMac"
        ditherItem.action = #selector(toggleDither)
        ditherItem.target = self
        loginItem.title = "Start at login"
        loginItem.action = #selector(toggleLogin)
        loginItem.target = self
        portItem.title = "Port..."
        portItem.action = #selector(askPort)
        portItem.target = self
        wifiItem.title = "Allow Wi-Fi connections"
        wifiItem.action = #selector(toggleWiFi)
        wifiItem.target = self
        detailItem.title = "Detailed log"
        detailItem.action = #selector(toggleDetailedLog)
        detailItem.target = self
        sleepItem.title = "iMac screen off after..."
        sleepItem.action = #selector(askSleep)
        sleepItem.target = self

        for b in bitrates {
            let mi = NSMenuItem(title: "\(b) Mbit/s", action: #selector(pickBitrate(_:)), keyEquivalent: "")
            mi.tag = b
            mi.target = self
            bitrateMenu.addItem(mi)
        }
        for r in rates {
            let mi = NSMenuItem(title: "\(r) fps", action: #selector(pickFps(_:)), keyEquivalent: "")
            mi.tag = r
            mi.target = self
            fpsMenu.addItem(mi)
        }
        for c in Codec.allCases {
            let mi = NSMenuItem(title: c.name, action: #selector(pickCodec(_:)), keyEquivalent: "")
            mi.tag = c.rawValue
            mi.target = self
            codecMenu.addItem(mi)
        }
        codecMenu.autoenablesItems = false
        let codecItem = NSMenuItem(title: "Codec", action: nil, keyEquivalent: "")
        codecItem.submenu = codecMenu
        codecItem.representedObject = "H.264 is light for old computers. H.265 needs less bandwidth but more work on the iMac. 10-bit can reduce the bands in soft shades."
        controlItem.title = "Control iMac"
        controlItem.action = #selector(toggleControl)
        controlItem.target = self
        controlItem.keyEquivalent = "i"
        controlItem.keyEquivalentModifierMask = [.control, .option, .command]
        controlItem.representedObject = "Shows the iMac's own desktop and uses this mouse and keyboard on it. The same keys bring you back."
        pairItem.title = "Pair with iMac..."
        pairItem.action = #selector(startPairing)
        pairItem.target = self
        pairItem.representedObject = "Lets this Mac control the iMac, with a code shown on the iMac screen."
        let bitrateItem = NSMenuItem(title: "Video quality (bitrate)", action: nil, keyEquivalent: "")
        bitrateItem.submenu = bitrateMenu
        let fpsItem = NSMenuItem(title: "Frame rate", action: nil, keyEquivalent: "")
        fpsItem.submenu = fpsMenu

        let restartItem = NSMenuItem(title: "Restart stream", action: #selector(restartStream), keyEquivalent: "")
        restartItem.target = self
        let setupItem = NSMenuItem(title: "Setup...", action: #selector(openSetup), keyEquivalent: "")
        setupItem.target = self
        let logItem = NSMenuItem(title: "Open log", action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        let quitItem = NSMenuItem(title: "Quit Remote Monitor Server", action: #selector(quit), keyEquivalent: "")
        quitItem.target = self

        // Help text of each entry, shown at the bottom of its menu (see addHelp).
        enableItem.representedObject = "Sends the picture to the iMac."
        offItem.representedObject = "Turns the iMac screen off. Any key or mouse movement turns it back on."
        bitrateItem.representedObject = "Higher values give a sharper picture and use more bandwidth."
        fpsItem.representedObject = "Frames per second sent to the iMac."
        cursorItem.representedObject = "Includes the mouse pointer in the picture."
        pacingItem.representedObject = "Sends frames at regular intervals for smoother motion."
        refineItem.representedObject = "Sends a sharper frame after the picture stops changing."
        rangeItem.representedObject = "Uses the full color range, for deeper blacks and whites."
        ditherItem.representedObject = "Needed by iMacs that cannot show 10-bit pictures. Turn it off if the iMac has a recent macOS and a 10-bit screen."
        wifiItem.representedObject = "Also accepts the iMac over Wi-Fi. When off, only the cable is allowed."
        portItem.representedObject = "Changes the TCP port used by the server."
        loginItem.representedObject = "Starts the server when you log in."
        sleepItem.representedObject = "How long the iMac waits without a picture before turning its screen off."
        setupItem.representedObject = "Checks permissions, startup and the iMac connection."
        restartItem.representedObject = "Restarts screen capture and video encoding."
        detailItem.representedObject = "Writes streaming statistics to the log every 5 seconds."
        logItem.representedObject = "Opens the server log file."
        quitItem.representedObject = "Stops the server until it is opened again or you log in."

        func symbol(_ mi: NSMenuItem, _ name: String) {
            mi.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        }
        func group(_ title: String, _ icon: String, _ help: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for mi in items { sub.addItem(mi) }
            addHelp(to: sub)
            parent.submenu = sub
            parent.representedObject = help
            symbol(parent, icon)
            return parent
        }
        symbol(enableItem, "play.circle")
        symbol(offItem, "moon")
        symbol(controlItem, "keyboard")
        symbol(quitItem, "power")

        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(enableItem)
        menu.addItem(controlItem)
        menu.addItem(offItem)
        menu.addItem(.separator())
        menu.addItem(group("Picture", "photo", "Quality, codec and look of the picture on the iMac.",
                           [bitrateItem, fpsItem, codecItem, .separator(), cursorItem, pacingItem, refineItem, rangeItem, ditherItem]))
        menu.addItem(group("Connection", "network", "Pairing with the iMac and network settings.", [pairItem, wifiItem, portItem]))
        menu.addItem(group("General", "gearshape", "Startup, screen off delay and setup.", [loginItem, sleepItem, .separator(), setupItem]))
        menu.addItem(group("Troubleshooting", "wrench.and.screwdriver", "Restart the stream and read the log.", [restartItem, detailItem, logItem]))
        menu.addItem(.separator())
        menu.addItem(quitItem)
        addHelp(to: menu)
        item.menu = menu

        if let b = item.button {
            if let img = NSImage(systemSymbolName: "display", accessibilityDescription: "Remote Monitor") {
                img.isTemplate = true
                b.image = img
            } else {
                b.title = "RM"
            }
        }
        refresh()
        observeStandby()
        registerResumeHotKey()
    }

    // Suspends the stream before standby and resumes it on wake.
    private func observeStandby() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            // Wait (at most 2 seconds) so the connection is closed before the Mac sleeps.
            let done = DispatchSemaphore(value: 0)
            self.server.q.async {
                self.server.setAsleep(true)
                done.signal()
            }
            _ = done.wait(timeout: .now() + 2)
        }
        // The screen wake notification is a fallback in case the system one is missed.
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self = self else { return }
                self.server.q.async { self.server.setAsleep(false) }
            }
        }
    }

    // Control-Option-Command-M turns streaming back on even when no screen is visible.
    // A Carbon hot key needs no Accessibility permission.
    private func registerResumeHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            var pressed = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            let me = Unmanaged<MenuController>.fromOpaque(userData!).takeUnretainedValue()
            if pressed.id == 2 { me.toggleControl() } else { me.resumeStreaming() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        let id = EventHotKeyID(signature: OSType(0x524D4F4E), id: 1)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(controlKey | optionKey | cmdKey), id,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr { log("resume hot key not available (\(status))") }
        // Control-Option-Command-I starts the control of the iMac (InputTap uses the same keys to end it).
        let st = RegisterEventHotKey(UInt32(kVK_ANSI_I), UInt32(controlKey | optionKey | cmdKey),
                                     EventHotKeyID(signature: OSType(0x524D4F4E), id: 2),
                                     GetApplicationEventTarget(), 0, &controlKeyRef)
        if st != noErr { log("control hot key not available (\(st))") }
    }

    func resumeStreaming() {
        enabled = true
        wakeTimer?.invalidate()
        server.q.async {
            self.server.setAsleep(false)
            self.server.turnMonitorOn()
            self.server.setEnabled(true)
        }
        refresh()
    }

    func update(_ st: Status) {
        status = st
        refresh()
    }

    func refresh() {
        if !status.enabled {
            statusLine.title = "Streaming disabled"
        } else if status.streaming {
            statusLine.title = "iMac connected (\(status.width)x\(status.height), \(status.codec.name))"
        } else {
            statusLine.title = "Waiting for iMac..."
        }
        enableItem.state = enabled ? .on : .off
        cursorItem.state = showCursor ? .on : .off
        pacingItem.state = pacing ? .on : .off
        refineItem.state = refine ? .on : .off
        rangeItem.state = fullRange ? .on : .off
        ditherItem.state = dither ? .on : .off
        wifiItem.state = allowWiFi ? .on : .off
        detailItem.state = detailedLog ? .on : .off
        loginItem.state = startsAtLogin ? .on : .off
        for mi in codecMenu.items {
            mi.state = mi.tag == status.codec.rawValue ? .on : .off
            mi.isEnabled = mi.tag == 0 || (mi.tag == Codec.hevc10.rawValue ? status.canHEVC10 : status.canHEVC)
        }
        for mi in bitrateMenu.items { mi.state = mi.tag == bitrateMbit ? .on : .off }
        for mi in fpsMenu.items { mi.state = mi.tag == fps ? .on : .off }
        // The icon is dimmed while the iMac is not receiving the picture.
        item.button?.appearsDisabled = !(status.enabled && status.streaming)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
        helpLabels[ObjectIdentifier(menu)]?.stringValue = helpHint
    }

    // Adds a text area at the bottom of a menu that explains the highlighted entry.
    // Unlike a tooltip it never covers the entries or a submenu.
    private func addHelp(to menu: NSMenu) {
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 64))
        box.autoresizingMask = [.width]
        let label = NSTextField(wrappingLabelWithString: helpHint)
        label.frame = NSRect(x: 14, y: 2, width: 262, height: 58)
        label.autoresizingMask = [.width]
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false
        box.addSubview(label)
        let mi = NSMenuItem()
        mi.view = box
        menu.addItem(.separator())
        menu.addItem(mi)
        menu.delegate = self
        helpLabels[ObjectIdentifier(menu)] = label
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        helpLabels[ObjectIdentifier(menu)]?.stringValue = item?.representedObject as? String ?? helpHint
    }

    @objc func toggleEnabled() {
        enabled.toggle()
        let on = enabled
        server.q.async { self.server.setEnabled(on) }
        refresh()
    }

    // Turns the iMac screen off until a key is pressed or the mouse is used on this Mac.
    @objc func turnOffMonitor() {
        wakeTimer?.invalidate()
        server.q.async { self.server.turnMonitorOff() }
        let start = Date()
        let anyInput = CGEventType(rawValue: ~0)!
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] t in
            guard let self = self else { return }
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            // Input newer than 3 seconds after the click (the click itself is ignored).
            if idle < Date().timeIntervalSince(start) - 3 {
                t.invalidate()
                self.server.q.async { self.server.turnMonitorOn() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        wakeTimer = timer
    }

    @objc func pickBitrate(_ sender: NSMenuItem) {
        bitrateMbit = sender.tag
        UserDefaults.standard.set(bitrateMbit, forKey: "bitrateMbit")
        let v = bitrateMbit * 1_000_000
        server.q.async { self.server.bitrate = v; self.server.restartPipeline() }
        refresh()
    }

    @objc func pickFps(_ sender: NSMenuItem) {
        fps = sender.tag
        UserDefaults.standard.set(fps, forKey: "fps")
        let v = fps
        server.q.async { self.server.fps = v; self.server.restartPipeline() }
        refresh()
    }

    // A new codec is kept only if the user confirms within 30 seconds: with a black screen the previous codec comes back by itself.
    @objc func pickCodec(_ sender: NSMenuItem) {
        let previous = status.codec
        guard let chosen = Codec(rawValue: sender.tag), chosen != previous else { return }
        server.q.async { self.server.setCodec(chosen) }
        if confirm(chosen.name, orBackTo: previous.name) {
            UserDefaults.standard.set(chosen.rawValue, forKey: "codec")
        } else {
            server.q.async { self.server.setCodec(previous) }
        }
    }

    // Without dithering the iMac may be unable to show 10-bit pictures, so the change needs the same confirmation.
    @objc func toggleDither() {
        let on = !dither
        applyDither(on)
        if !on && status.codec == .hevc10 && !confirm("10-bit without dithering", orBackTo: "dithering") {
            applyDither(true)
        }
        UserDefaults.standard.set(dither, forKey: "dither")
    }

    private func applyDither(_ on: Bool) {
        dither = on
        server.q.async {
            self.server.dither = on
            // As for the codec, the client starts again when the change affects the picture.
            if self.server.activeCodec == .hevc10 { self.server.dropClient() } else { self.server.sendConfig() }
        }
        refresh()
    }

    // Returns false when the user refuses or does not answer within 30 seconds.
    private func confirm(_ chosen: String, orBackTo previous: String) -> Bool {
        let seconds = 30
        let alert = NSAlert()
        alert.messageText = "Keep \(chosen)?"
        alert.informativeText = "Going back to \(previous) in \(seconds) seconds."
        alert.addButton(withTitle: "Go back to \(previous)")   // also the answer to the Return key
        alert.addButton(withTitle: "Keep \(chosen)")
        let end = Date().addingTimeInterval(Double(seconds))
        let timer = Timer(timeInterval: 0.5, repeats: true) { t in
            let left = Int(end.timeIntervalSinceNow.rounded(.up))
            if left <= 0 {
                t.invalidate()
                NSApp.abortModal()
            } else {
                alert.informativeText = "Going back to \(previous) in \(left) seconds."
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        NSApp.activate(ignoringOtherApps: true)
        let answer = alert.runModal()
        timer.invalidate()
        alert.window.orderOut(nil)
        return answer == .alertSecondButtonReturn
    }

    // MARK: control of the iMac

    @objc func toggleControl() {
        server.q.async { self.server.toggleControl() }
    }

    @objc func startPairing() {
        server.q.async { self.server.requestPairing() }
    }

    private func ask(_ title: String, _ info: String, _ buttons: [String]) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        for b in buttons { alert.addButton(withTitle: b) }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    func controlNotice(_ n: ControlNotice) {
        switch n {
        case .notConnected:
            _ = ask("The iMac is not connected", "Wait until the iMac shows this screen, then try again.", ["OK"])
        case .clientTooOld:
            _ = ask("Update the iMac app", "The Remote Monitor Client on the iMac does not support this. Install the current version.", ["OK"])
        case .notPaired:
            if ask("Pair with the iMac", "The iMac accepts this mouse and keyboard only after pairing. A code will appear at the top of its screen.",
                   ["Pair", "Cancel"]) { startPairing() }
        case .enterCode(let salt):
            enterCode(salt)
        case .wrongCode:
            _ = ask("The code does not match", "Choose Connection > Pair with iMac... to get a new code.", ["OK"])
        case .paired:
            _ = ask("Paired", "Press Control-Option-Command-I to use the iMac, and again to come back.", ["OK"])
        case .noPermission:
            if ask("Accessibility permission needed", "To send mouse and keyboard to the iMac, allow RemoteMonitorServer in Privacy & Security > Accessibility.",
                   ["Open Settings", "Cancel"]) {
                // Adds the app to the list in the settings.
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
        case .secureInput:
            _ = ask("A password field is active on this Mac", "While it is active the keyboard cannot be sent to the iMac. Leave the field and try again.", ["OK"])
        case .noAnswer:
            _ = ask("The iMac did not answer", "Try again.", ["OK"])
        case .saveFailed:
            _ = ask("Pairing could not be saved", "Check the permissions of ~/Library/Application Support.", ["OK"])
        }
    }

    private func enterCode(_ salt: Data) {
        let alert = NSAlert()
        alert.messageText = "Type the code shown on the iMac"
        alert.informativeText = "It is at the top of the screen. Dashes and lowercase letters do not matter."
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        let ok = alert.runModal() == .alertFirstButtonReturn
        let code = field.stringValue.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        server.q.async {
            if ok { self.server.submitCode(code, salt: salt) } else { self.server.sendToClient(.pairEnd) }
        }
    }

    @objc func toggleCursor() {
        showCursor.toggle()
        UserDefaults.standard.set(showCursor, forKey: "showCursor")
        let v = showCursor
        server.q.async { self.server.showCursor = v; self.server.restartPipeline() }
        refresh()
    }

    var startsAtLogin: Bool { FileManager.default.fileExists(atPath: agentPlist) }

    @objc func openSetup() { setup?.show() }

    // "Start at login" is a LaunchAgent that starts this app and restarts it after a crash (not after Quit).
    @objc func toggleLogin() {
        // The path of a temporary copy is not valid at the next login.
        if SetupWindow.runsFromTemporaryCopy && !startsAtLogin { openSetup(); return }
        if FileManager.default.fileExists(atPath: agentPlist) {
            try? FileManager.default.removeItem(atPath: agentPlist)
        } else {
            let log = NSHomeDirectory() + "/Library/Logs/RemoteMonitorServer.log"
            let plist: [String: Any] = [
                "Label": "local.remotemonitor.server",
                "ProgramArguments": [Bundle.main.executablePath ?? ""],
                "RunAtLoad": true,
                "KeepAlive": ["SuccessfulExit": false],
                "ProcessType": "Interactive",
                "StandardOutPath": log,
                "StandardErrorPath": log
            ]
            try? FileManager.default.createDirectory(atPath: (agentPlist as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            _ = (plist as NSDictionary).write(toFile: agentPlist, atomically: true)
        }
        refresh()
    }

    // Small dialog with a number field.
    func askNumber(_ title: String, _ info: String, _ current: Int) -> Int? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.stringValue = String(current)
        alert.accessoryView = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return Int(field.stringValue.trimmingCharacters(in: .whitespaces))
    }

    @objc func askPort() {
        let current = Int(server.listenPort)
        guard let v = askNumber("TCP port", "Port the iMac connects to (1024-65535, default 54321). The iMac finds it automatically.", current),
              v >= 1024, v <= 65535 else { return }
        UserDefaults.standard.set(v, forKey: "port")
        server.q.async { self.server.restartListener() }
    }

    @objc func askSleep() {
        let current = UserDefaults.standard.integer(forKey: "sleepAfter")
        guard let v = askNumber("iMac screen off after (seconds)", "When this Mac is off or the stream is disabled, the iMac turns its screen off after this time (5-3600).",
                                current >= 5 ? current : 30),
              v >= 5, v <= 3600 else { return }
        UserDefaults.standard.set(v, forKey: "sleepAfter")
        server.q.async { self.server.sleepAfter = v; self.server.sendConfig() }
    }

    // When it is turned off, a client connected over Wi-Fi is dropped and refused.
    @objc func toggleWiFi() {
        allowWiFi.toggle()
        UserDefaults.standard.set(allowWiFi, forKey: "allowWiFi")
        let v = allowWiFi
        server.q.async { self.server.allowWiFi = v; self.server.dropClient() }
        refresh()
    }

    // Statistics in the log, for troubleshooting.
    @objc func toggleDetailedLog() {
        detailedLog.toggle()
        UserDefaults.standard.set(detailedLog, forKey: "detailedLog")
        let v = detailedLog
        server.q.async { self.server.detailedLog = v }
        refresh()
    }

    @objc func toggleRange() {
        fullRange.toggle()
        UserDefaults.standard.set(fullRange, forKey: "fullRange")
        let v = fullRange
        server.q.async { self.server.fullRange = v; self.server.restartPipeline() }
        refresh()
    }

    @objc func toggleRefine() {
        refine.toggle()
        UserDefaults.standard.set(refine, forKey: "refine")
        let v = refine
        server.q.async { self.server.refine = v }
        refresh()
    }

    @objc func togglePacing() {
        pacing.toggle()
        UserDefaults.standard.set(pacing, forKey: "pacing")
        let v = pacing
        server.q.async { self.server.pacing = v; self.server.restartPipeline() }
        refresh()
    }

    // The iMac client reconnects by itself within a few seconds.
    @objc func restartStream() {
        server.q.async { self.server.dropClient() }
    }

    @objc func openLog() {
        let path = NSHomeDirectory() + "/Library/Logs/RemoteMonitorServer.log"
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }
}

// MARK: - Setup window

// Shown at the first start, whenever the Screen Recording permission is missing, and from the menu ("Setup...").
final class SetupWindow: NSObject, NSWindowDelegate {
    private unowned let menu: MenuController
    private var window: NSWindow?
    private var timer: Timer?

    private let moveIcon = NSImageView()
    private let permissionIcon = NSImageView()
    private let loginIcon = NSImageView()
    private let clientIcon = NSImageView()
    private let permissionText = NSTextField(wrappingLabelWithString: "")
    private let clientText = NSTextField(wrappingLabelWithString: "")
    private let settingsButton = NSButton()
    private let restartButton = NSButton()
    private let loginBox = NSButton()
    private var moveRow = NSView()

    init(menu: MenuController) {
        self.menu = menu
        super.init()
    }

    // macOS runs a downloaded app from a temporary read-only copy until it is moved with the Finder.
    static var runsFromTemporaryCopy: Bool { Bundle.main.bundlePath.contains("/AppTranslocation/") }

    var isNeeded: Bool {
        if !CGPreflightScreenCaptureAccess() || SetupWindow.runsFromTemporaryCopy { return true }
        return !UserDefaults.standard.bool(forKey: "setupDone") && !menu.startsAtLogin
    }

    func show() {
        if window == nil { build() }
        refresh()
        timer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        UserDefaults.standard.set(true, forKey: "setupDone")
    }

    private func build() {
        settingsButton.title = "Open Settings..."
        settingsButton.action = #selector(openSettings)
        restartButton.title = "Restart App"
        restartButton.action = #selector(restart)
        for b in [settingsButton, restartButton] {
            b.bezelStyle = .rounded
            b.target = self
        }
        loginBox.setButtonType(.switch)
        loginBox.title = "Start at login"
        loginBox.target = self
        loginBox.action = #selector(toggleLogin)
        let done = NSButton(title: "Done", target: self, action: #selector(close))
        done.keyEquivalent = "\r"

        moveRow = row(moveIcon, "Move the app to the Applications folder",
                      NSTextField(wrappingLabelWithString: "Quit the app from its menu, move it with the Finder, then open it again."), [])
        let rows = [
            moveRow,
            row(permissionIcon, "Allow Screen Recording", permissionText, [settingsButton, restartButton]),
            row(loginIcon, "Start automatically",
                NSTextField(wrappingLabelWithString: "The iMac shows the picture every time you log in to this Mac."), [loginBox]),
            row(clientIcon, "Connect the iMac", clientText, [])
        ]
        // The flexible space pushes the button to the right edge.
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let bottom = NSStackView(views: [space, done])
        bottom.widthAnchor.constraint(equalToConstant: 410).isActive = true
        let stack = NSStackView(views: rows + [bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 360),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Remote Monitor Setup"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = stack
        window = w
    }

    // One step: state icon, title, explanation and its controls.
    private func row(_ icon: NSImageView, _ title: String, _ detail: NSTextField, _ controls: [NSView]) -> NSView {
        let heading = NSTextField(labelWithString: title)
        heading.font = .boldSystemFont(ofSize: 13)
        detail.preferredMaxLayoutWidth = 380
        detail.textColor = .secondaryLabelColor
        var views: [NSView] = [heading, detail]
        if !controls.isEmpty { views.append(NSStackView(views: controls)) }
        let text = NSStackView(views: views)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 5
        text.widthAnchor.constraint(equalToConstant: 380).isActive = true
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let line = NSStackView(views: [icon, text])
        line.alignment = .top
        line.spacing = 10
        return line
    }

    private func mark(_ icon: NSImageView, _ ok: Bool) {
        icon.image = NSImage(systemSymbolName: ok ? "checkmark.circle.fill" : "circle",
                             accessibilityDescription: ok ? "Done" : "To do")
        icon.contentTintColor = ok ? .systemGreen : .secondaryLabelColor
    }

    private func refresh() {
        let temporary = SetupWindow.runsFromTemporaryCopy
        let allowed = CGPreflightScreenCaptureAccess()
        moveRow.isHidden = !temporary
        mark(moveIcon, !temporary)
        mark(permissionIcon, allowed)
        permissionText.stringValue = allowed
            ? "Allowed."
            : "Open Settings, turn on RemoteMonitorServer in the list, then restart the app."
        settingsButton.isHidden = allowed
        restartButton.isHidden = allowed
        loginBox.isEnabled = !temporary
        loginBox.state = menu.startsAtLogin ? .on : .off
        mark(loginIcon, menu.startsAtLogin)
        mark(clientIcon, menu.status.streaming)
        clientText.stringValue = menu.status.streaming
            ? "Connected (\(menu.status.width)x\(menu.status.height))."
            : "Connect the Ethernet cable and open RemoteMonitorClient on the iMac. It is found automatically."

        // Fit the window to its content, which changes with the state of the steps.
        if let w = window, let content = w.contentView {
            content.layoutSubtreeIfNeeded()
            let size = content.fittingSize
            if abs(size.height - content.frame.height) > 1 || abs(size.width - content.frame.width) > 1 { w.setContentSize(size) }
        }
    }

    @objc private func openSettings() {
        // The request adds the app to the Screen Recording list.
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // The permission takes effect only in a new process.
    @objc private func restart() {
        if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "local.remotemonitor.server" {
            exit(1)   // started by the LaunchAgent: launchd starts it again after a non-zero exit
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        do {
            try p.run()
            NSApp.terminate(nil)
        } catch {
            log("restart failed: \(error)")
        }
    }

    @objc private func toggleLogin() {
        menu.toggleLogin()
        refresh()
    }

    @objc private func close() { window?.close() }
}

// MARK: - main

let config = Config.parse()
log("RemoteMonitorServer starting, port \(config.port)")

// The setup window asks for the permission.
if !CGPreflightScreenCaptureAccess() { log("screen recording permission missing") }

// Keep the process out of App Nap so frames are never delayed.
let activity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
    reason: "Streaming the virtual display")
_ = activity

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let server = Server(cfg: config)
let menuController = MenuController(server: server)
let setupWindow = SetupWindow(menu: menuController)
menuController.setup = setupWindow
server.onStatus = { st in menuController.update(st) }
server.onControl = { n in menuController.controlNotice(n) }
server.start()
if setupWindow.isNeeded { DispatchQueue.main.async { setupWindow.show() } }
app.run()
