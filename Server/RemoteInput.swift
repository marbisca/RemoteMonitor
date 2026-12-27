import Cocoa
import CommonCrypto

// Control of the iMac with the mouse and keyboard of this Mac: pairing key, encryption and input capture.

// MARK: - Input event

// One mouse or keyboard event. It is always 48 bytes, so its length does not reveal what it is.
struct InputEvent {
    enum Kind: UInt8 {
        case move = 1, buttonDown, buttonUp, scroll, keyDown, keyUp, modifier
        case start = 8       // the iMac shows its own desktop
        case stop = 9        // the iMac shows the stream again
        case paired = 10     // proves to the iMac that the code was right
    }

    var kind: Kind
    var button: UInt8 = 0
    var click: UInt8 = 0          // click count (2 = double click)
    var bit: Bool = false         // key: repeated; modifier: pressed; scroll: trackpad
    var key: UInt16 = 0
    var phase: UInt8 = 0
    var momentum: UInt8 = 0
    var flags: UInt32 = 0
    var a = 0.0, b = 0.0          // move: x, y; scroll: vertical, horizontal (pixels)
    var c = 0.0, d = 0.0          // scroll: vertical, horizontal (lines)

    init(_ kind: Kind) { self.kind = kind }

    func encoded() -> Data {
        var out = Data([kind.rawValue, button, click, bit ? 1 : 0, UInt8(key >> 8), UInt8(key & 0xff), phase, momentum])
        out.appendU32(flags)
        for v in [a, b, c, d] {
            let limited = max(-10_000_000, min(10_000_000, v * 100))
            out.appendU32(UInt32(bitPattern: Int32(limited)))
        }
        out.append(Data(count: 48 - out.count))
        return out
    }
}

// MARK: - Encryption

enum ControlCrypto {
    static func randomBytes(_ n: Int) -> Data {
        Data((0..<n).map { _ in UInt8.random(in: 0...255) })   // cryptographically secure on macOS
    }

    static func hmac(_ key: Data, _ parts: [Data]) -> Data {
        let k = [UInt8](key)
        var m = [UInt8]()
        for p in parts { m.append(contentsOf: p) }
        var out = [UInt8](repeating: 0, count: 32)
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), k, k.count, m, m.count, &out)
        return Data(out)
    }

    static func label(_ s: String) -> Data { Data(s.utf8) }

    // Comparison whose duration does not depend on the content.
    static func equal(_ x: Data, _ y: Data) -> Bool {
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for (i, j) in zip(x, y) { diff |= i ^ j }
        return diff == 0
    }

    // Long-term key from the 12-character code (60 random bits) shown by the iMac.
    static func deriveKey(code: String, salt: Data) -> Data? {
        let s = [UInt8](salt)
        var out = [UInt8](repeating: 0, count: 32)
        let st = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), code, code.utf8.count, s, s.count,
                                      CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 100_000, &out, 32)
        return st == Int32(kCCSuccess) ? Data(out) : nil
    }

    // AES-256 in counter mode; the message number makes every counter block unique.
    static func encrypt(_ plain: Data, key: Data, seq: UInt64) -> Data? {
        let k = [UInt8](key), p = [UInt8](plain)
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { iv[i] = UInt8((seq >> UInt64(56 - 8 * i)) & 0xff) }
        var ref: CCCryptorRef?
        guard CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                      CCPadding(ccNoPadding), iv, k, k.count, nil, 0, 0,
                                      CCModeOptions(kCCModeOptionCTR_BE), &ref) == CCCryptorStatus(kCCSuccess),
              let cryptor = ref else { return nil }
        defer { CCCryptorRelease(cryptor) }
        var out = [UInt8](repeating: 0, count: p.count)
        var moved = 0
        guard CCCryptorUpdate(cryptor, p, p.count, &out, out.count, &moved) == CCCryptorStatus(kCCSuccess),
              moved == p.count else { return nil }
        return Data(out)
    }
}

// The pairing key is a file readable only by this user.
enum PairingStore {
    private static var folder: String { NSHomeDirectory() + "/Library/Application Support/RemoteMonitor" }
    private static var path: String { folder + "/pairing.key" }

    static func load() -> Data? {
        guard let d = FileManager.default.contents(atPath: path), d.count == 32 else { return nil }
        return d
    }

    static func save(_ key: Data) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.removeItem(atPath: path)
        return fm.createFile(atPath: path, contents: key, attributes: [.posixPermissions: 0o600])
    }
}

// MARK: - Input capture

// While it runs, mouse and keyboard events go to onEvent instead of the apps of this Mac.
// Needs the Accessibility permission. Control-Option-Command-I always ends it.
final class InputTap {
    static let exitKey = Int64(34)   // I

    private let onEvent: (InputEvent) -> Void
    private let onExit: () -> Void
    private var port: CFMachPort?
    private var loop: CFRunLoop?
    // Used by the capture thread only.
    private var heldKeys = Set<Int64>()
    private var heldButtons = Set<Int64>()
    private var finished = false

    init(onEvent: @escaping (InputEvent) -> Void, onExit: @escaping () -> Void) {
        self.onEvent = onEvent
        self.onExit = onExit
    }

    func start() -> Bool {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .mouseMoved,
                                    .leftMouseDragged, .rightMouseDragged, .keyDown, .keyUp, .flagsChanged,
                                    .scrollWheel, .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        var mask: CGEventMask = 0
        for t in types { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            // This closure keeps the object alive until the run loop ends.
            let me = Unmanaged.passUnretained(self).toOpaque()
            let p = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: mask, callback: { _, type, event, info in
                guard let info = info else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<InputTap>.fromOpaque(info).takeUnretainedValue()
                return tap.handle(type, event) ? nil : Unmanaged.passUnretained(event)
            }, userInfo: me)
            guard let port = p, let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
                ready.signal()
                return
            }
            self.port = port
            self.loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            ready.signal()
            CFRunLoopRun()
            withExtendedLifetime(self) {}
        }
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        guard port != nil else { return false }
        // The pointer of this Mac stays where it is; the events still carry the movement.
        CGAssociateMouseAndMouseCursorPosition(0)
        return true
    }

    func stop() {
        if let p = port {
            CGEvent.tapEnable(tap: p, enable: false)
            CFMachPortInvalidate(p)
        }
        if let l = loop { CFRunLoopStop(l) }
        port = nil
        loop = nil
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    // Returns true when the event must not reach this Mac.
    private func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if !finished, let p = port { CGEvent.tapEnable(tap: p, enable: true) }
            return false
        }
        if finished { return false }

        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            var ev = InputEvent(.move)
            ev.a = e.getDoubleValueField(.mouseEventDeltaX)
            ev.b = e.getDoubleValueField(.mouseEventDeltaY)
            ev.flags = UInt32(truncatingIfNeeded: e.flags.rawValue)
            onEvent(ev)

        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            let down = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
            let number = e.getIntegerValueField(.mouseEventButtonNumber)
            // The release of a button pressed before the capture started belongs to this Mac.
            if down { heldButtons.insert(number) } else if heldButtons.remove(number) == nil { return false }
            var ev = InputEvent(down ? .buttonDown : .buttonUp)
            ev.button = UInt8(clamping: number)
            ev.click = UInt8(clamping: e.getIntegerValueField(.mouseEventClickState))
            ev.flags = UInt32(truncatingIfNeeded: e.flags.rawValue)
            onEvent(ev)

        case .scrollWheel:
            var ev = InputEvent(.scroll)
            ev.bit = e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            ev.a = e.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            ev.b = e.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            ev.c = e.getDoubleValueField(.scrollWheelEventDeltaAxis1)
            ev.d = e.getDoubleValueField(.scrollWheelEventDeltaAxis2)
            ev.phase = UInt8(clamping: e.getIntegerValueField(.scrollWheelEventScrollPhase))
            ev.momentum = UInt8(clamping: e.getIntegerValueField(.scrollWheelEventMomentumPhase))
            ev.flags = UInt32(truncatingIfNeeded: e.flags.rawValue)
            onEvent(ev)

        case .keyDown, .keyUp:
            let key = e.getIntegerValueField(.keyboardEventKeycode)
            let isRepeat = e.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if type == .keyDown {
                if key == InputTap.exitKey, !isRepeat,
                   e.flags.contains([.maskControl, .maskAlternate, .maskCommand]) {
                    finished = true      // from now on every event reaches this Mac
                    onExit()
                    return true
                }
                // Repeats of a key pressed before the capture started are dropped.
                if isRepeat && !heldKeys.contains(key) { return true }
                heldKeys.insert(key)
            } else if heldKeys.remove(key) == nil {
                return false
            }
            var ev = InputEvent(type == .keyDown ? .keyDown : .keyUp)
            ev.key = UInt16(clamping: key)
            ev.bit = isRepeat
            ev.flags = UInt32(truncatingIfNeeded: e.flags.rawValue)
            onEvent(ev)

        case .flagsChanged:
            let key = e.getIntegerValueField(.keyboardEventKeycode)
            // Bit of each physical modifier key in the event flags.
            let bits: [Int64: UInt64] = [59: 0x1, 56: 0x2, 60: 0x4, 55: 0x8, 54: 0x10, 58: 0x20, 61: 0x40,
                                         62: 0x2000, 57: 0x10000, 63: 0x800000]
            let down = e.flags.rawValue & (bits[key] ?? 0) != 0
            if key != 57 {   // Caps Lock is a state, not a held key
                if down { heldKeys.insert(key) } else if heldKeys.remove(key) == nil { return false }
            }
            var ev = InputEvent(.modifier)
            ev.key = UInt16(clamping: key)
            ev.bit = down
            ev.flags = UInt32(truncatingIfNeeded: e.flags.rawValue)
            onEvent(ev)

        default:
            return false
        }
        return true
    }
}
