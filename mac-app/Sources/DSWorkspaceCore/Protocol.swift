import Foundation

/// Binary protocol shared with `glasses-agent/src/protocol.h`.
/// - Reliable TCP channel: fixed 12-byte little-endian frames (plus variable-length `commitText`)
/// - Fast UDP channel: fixed 20-byte authenticated datagrams for relative mouse moves & keepalive
public enum DSWProtocol {
    public static let magic: UInt8 = 0xD5
    public static let frameSize: Int = 12
    public static let udpMouseSize: Int = 20
    public static let tokenSize: Int = 8
    public static let maxTextBytes: Int = 4096
    public static let defaultPort: UInt16 = 27199
    public static let defaultUDPPort: UInt16 = 27200

    public enum MessageType: UInt8 {
        case keyReport = 0x01
        case mouseReport = 0x02
        case consumerKey = 0x03
        case releaseAll = 0x04
        case heartbeat = 0x05
        case pong = 0x06
        case auth = 0x07
        case commitText = 0x08
        case keepAlive = 0x09
        case scrollFloat = 0x0A
    }

    public static func encodeKeyReport(modifiers: UInt8, keys: [UInt8]) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: frameSize)
        frame[0] = magic
        frame[1] = MessageType.keyReport.rawValue
        frame[2] = modifiers
        frame[3] = 0 // reserved USB Boot Keyboard byte
        for idx in 0..<min(6, keys.count) {
            frame[4 + idx] = keys[idx]
        }
        return frame
    }

    public static func encodeMouseReport(
        buttons: UInt8,
        dx: Int16,
        dy: Int16,
        wheelV: Int8 = 0,
        wheelH: Int8 = 0
    ) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: frameSize)
        frame[0] = magic
        frame[1] = MessageType.mouseReport.rawValue
        frame[2] = buttons & 0x1F
        let udx = UInt16(bitPattern: dx)
        let udy = UInt16(bitPattern: dy)
        frame[3] = UInt8(udx & 0xFF)
        frame[4] = UInt8((udx >> 8) & 0xFF)
        frame[5] = UInt8(udy & 0xFF)
        frame[6] = UInt8((udy >> 8) & 0xFF)
        frame[7] = UInt8(bitPattern: wheelV)
        frame[8] = UInt8(bitPattern: wheelH)
        return frame
    }

    public static func encodeConsumerKey(usage: UInt16) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: frameSize)
        frame[0] = magic
        frame[1] = MessageType.consumerKey.rawValue
        frame[2] = UInt8(usage & 0xFF)
        frame[3] = UInt8((usage >> 8) & 0xFF)
        return frame
    }

    public static func encodeReleaseAll() -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: frameSize)
        frame[0] = magic
        frame[1] = MessageType.releaseAll.rawValue
        return frame
    }

    public static func encodeHeartbeat() -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: frameSize)
        frame[0] = magic
        frame[1] = MessageType.heartbeat.rawValue
        return frame
    }

    public static func encodeScrollFloat(vscroll: Double, hscroll: Double) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: frameSize)
        frame[0] = magic
        frame[1] = MessageType.scrollFloat.rawValue
        let vm = Int32(clamping: Int((vscroll * 1000.0).rounded()))
        let hm = Int32(clamping: Int((hscroll * 1000.0).rounded()))
        let uvm = UInt32(bitPattern: vm)
        let uhm = UInt32(bitPattern: hm)
        frame[2] = UInt8(uvm & 0xFF)
        frame[3] = UInt8((uvm >> 8) & 0xFF)
        frame[4] = UInt8((uvm >> 16) & 0xFF)
        frame[5] = UInt8((uvm >> 24) & 0xFF)
        frame[6] = UInt8(uhm & 0xFF)
        frame[7] = UInt8((uhm >> 8) & 0xFF)
        frame[8] = UInt8((uhm >> 16) & 0xFF)
        frame[9] = UInt8((uhm >> 24) & 0xFF)
        return frame
    }

    public static func encodeAuth(token: [UInt8]) -> [UInt8] {
        var frame = [UInt8](repeating: 0, count: frameSize)
        frame[0] = magic
        frame[1] = MessageType.auth.rawValue
        for i in 0..<min(tokenSize, token.count) {
            frame[2 + i] = token[i]
        }
        return frame
    }

    /// Encodes a UTF-8 string (Chinese, emoji, punctuation, etc.) into a 12-byte header + UTF-8 payload.
    /// Safely truncates at a UTF-8 scalar boundary if the string exceeds `maxTextBytes`.
    public static func encodeCommitText(_ text: String) -> [UInt8] {
        var utf8 = Array(text.utf8)
        if utf8.count > maxTextBytes {
            // Walk back to a valid UTF-8 character boundary
            var cut = maxTextBytes
            while cut > 0 && (utf8[cut] & 0xC0) == 0x80 {
                cut -= 1
            }
            utf8 = Array(utf8.prefix(cut))
        }
        var packet = [UInt8](repeating: 0, count: frameSize + utf8.count)
        packet[0] = magic
        packet[1] = MessageType.commitText.rawValue
        let len = UInt16(utf8.count)
        packet[2] = UInt8(len & 0xFF)
        packet[3] = UInt8((len >> 8) & 0xFF)
        if !utf8.isEmpty {
            packet.replaceSubrange(frameSize..<(frameSize + utf8.count), with: utf8)
        }
        return packet
    }

    public static func encodeUDPMouse(
        token: [UInt8],
        seq: UInt32,
        buttons: UInt8,
        dx: Int16,
        dy: Int16
    ) -> [UInt8] {
        var pkt = [UInt8](repeating: 0, count: udpMouseSize)
        pkt[0] = magic
        pkt[1] = MessageType.mouseReport.rawValue
        for i in 0..<min(tokenSize, token.count) {
            pkt[2 + i] = token[i]
        }
        pkt[10] = UInt8(seq & 0xFF)
        pkt[11] = UInt8((seq >> 8) & 0xFF)
        pkt[12] = UInt8((seq >> 16) & 0xFF)
        pkt[13] = UInt8((seq >> 24) & 0xFF)
        pkt[14] = buttons & 0x1F
        let udx = UInt16(bitPattern: dx)
        let udy = UInt16(bitPattern: dy)
        pkt[15] = UInt8(udx & 0xFF)
        pkt[16] = UInt8((udx >> 8) & 0xFF)
        pkt[17] = UInt8(udy & 0xFF)
        pkt[18] = UInt8((udy >> 8) & 0xFF)
        pkt[19] = 0
        return pkt
    }

    public static func encodeUDPKeepAlive(token: [UInt8], seq: UInt32) -> [UInt8] {
        var pkt = [UInt8](repeating: 0, count: udpMouseSize)
        pkt[0] = magic
        pkt[1] = MessageType.keepAlive.rawValue
        for i in 0..<min(tokenSize, token.count) {
            pkt[2 + i] = token[i]
        }
        pkt[10] = UInt8(seq & 0xFF)
        pkt[11] = UInt8((seq >> 8) & 0xFF)
        pkt[12] = UInt8((seq >> 16) & 0xFF)
        pkt[13] = UInt8((seq >> 24) & 0xFF)
        return pkt
    }

    public static func generateRandomToken() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: tokenSize)
        for i in 0..<tokenSize {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return bytes
    }

    public static func tokenHex(_ token: [UInt8]) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    public static func isPong(_ bytes: [UInt8]) -> Bool {
        bytes.count >= frameSize && bytes[0] == magic && bytes[1] == MessageType.pong.rawValue
    }
}
