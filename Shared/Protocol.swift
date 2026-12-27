import Foundation

// Wire protocol shared by the server (Mac mini) and the client (iMac).
// Every message on the TCP stream is: 1 byte type, 4 bytes big-endian payload length, payload.

enum MsgType: UInt8 {
    case hello = 1        // client -> server: width(4) height(4), big-endian, in points; newer clients add capabilities(4)
    case params = 2       // server -> client: spsLen(4) sps ppsLen(4) pps
    case frame = 3        // server -> client: flag(1 = keyframe) + H.264 or H.265 data with 4-byte lengths
    case requestKey = 4   // client -> server: ask for a keyframe
    case config = 7       // server -> client: seconds without a server after which the iMac screen turns off (u32),
                          // options (u32, optional): bit 0 = show 10-bit pictures without dithering
    case stats = 5        // client -> server: 12 x u32, measured over about 5 seconds:
                          // frames received, longest gap between frames (ms), process CPU (x10 %),
                          // average time to handle one frame (x100 ms), system CPU (x10 %),
                          // frames that needed a keyframe again, 1-minute load average (x100),
                          // slowest handling of one frame (x10 ms),
                          // pictures decoded, longest gap between pictures (ms), slowest decode (x10 ms),
                          // decoder (0 unknown, 1 software, 2 hardware)
    case paramsHEVC = 8   // server -> client: vpsLen(4) vps spsLen(4) sps ppsLen(4) pps
    // Control of the iMac with the mouse and keyboard of the server.
    case pairRequest = 9  // server -> client: show a pairing code on the screen
    case pairSalt = 10    // client -> server: salt(16) of the code being shown
    case controlOpen = 11    // server -> client: nonce(16)
    case controlAccept = 12  // client -> server: nonce(16) + proof(32) that it has the same key
    case controlInput = 13   // server -> client: encrypted event(48) + HMAC-SHA256(32)
    case controlRefused = 14 // client -> server: not paired
    case pairEnd = 15        // server -> client: hide the pairing code
}

// Capabilities sent by the client in hello.
let kCapHEVC: UInt32 = 1
let kCapControl: UInt32 = 2
let kCapHEVC10: UInt32 = 4     // shows H.265 10-bit

// Bonjour service type. The server advertises it without the trailing dot,
// the client browses with the trailing dot.
let kServiceType = "_imacmonitor._tcp"
let kBrowseType = "_imacmonitor._tcp."
let kDefaultPort: UInt16 = 54321

extension Data {
    // Append a 32-bit unsigned integer in big-endian order.
    mutating func appendU32(_ v: UInt32) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    // Read a 32-bit big-endian unsigned integer at the given offset.
    func u32(at offset: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 {
            v = (v << 8) | UInt32(self[self.startIndex + offset + i])
        }
        return v
    }
}

// Build a complete wire message.
func makeMessage(_ type: MsgType, _ payload: Data) -> Data {
    var d = Data()
    d.append(type.rawValue)
    d.appendU32(UInt32(payload.count))
    d.append(payload)
    return d
}
