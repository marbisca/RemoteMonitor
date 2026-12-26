import Foundation

// Wire protocol shared by the server (Mac mini) and the client (iMac).
// Every message on the TCP stream is: 1 byte type, 4 bytes big-endian payload length, payload.

enum MsgType: UInt8 {
    case hello = 1        // client -> server: width(4) height(4), big-endian, in points
    case params = 2       // server -> client: spsLen(4) sps ppsLen(4) pps
    case frame = 3        // server -> client: flag(1 = keyframe) + H.264 data in AVCC format
    case requestKey = 4   // client -> server: ask for a keyframe
    case config = 7       // server -> client: seconds without a server after which the iMac screen turns off (u32)
    case stats = 5        // client -> server: 12 x u32, measured over about 5 seconds:
                          // frames received, longest gap between frames (ms), process CPU (x10 %),
                          // average time to handle one frame (x100 ms), system CPU (x10 %),
                          // frames that needed a keyframe again, 1-minute load average (x100),
                          // slowest handling of one frame (x10 ms),
                          // pictures decoded, longest gap between pictures (ms), slowest decode (x10 ms),
                          // decoder (0 unknown, 1 software, 2 hardware)
}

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
