import CoreGraphics
import Foundation

// MARK: - Errors

enum WireError: Error, CustomStringConvertible {
    /// Not enough bytes buffered yet. The caller must keep the remainder and wait.
    case truncated
    case malformed(String)

    var description: String {
        switch self {
        case .truncated:
            return "truncated message"
        case .malformed(let detail):
            return detail
        }
    }
}

// MARK: - Primitives

/// Little-endian reader over a byte buffer.
///
/// F3P control messages carry no length prefix, so the only way to know whether a message is
/// complete is to try to parse it: `.truncated` means "wait for more bytes", every other error
/// is a protocol violation that cannot be resynchronised.
struct ByteReader {
    private let data: Data
    private(set) var cursor: Int

    init(_ data: Data) {
        self.data = data
        self.cursor = 0
    }

    var remaining: Int { data.count - cursor }
    var isAtEnd: Bool { cursor >= data.count }

    private func index(_ offset: Int) -> Data.Index {
        data.startIndex + offset
    }

    private mutating func require(_ count: Int) throws {
        guard count >= 0, cursor + count <= data.count else { throw WireError.truncated }
    }

    mutating func u8() throws -> UInt8 {
        try require(1)
        defer { cursor += 1 }
        return data[index(cursor)]
    }

    mutating func u16() throws -> UInt16 {
        try require(2)
        defer { cursor += 2 }
        return UInt16(data[index(cursor)])
            | (UInt16(data[index(cursor + 1)]) << 8)
    }

    mutating func i16() throws -> Int16 {
        Int16(bitPattern: try u16())
    }

    mutating func u32() throws -> UInt32 {
        try require(4)
        defer { cursor += 4 }
        var value: UInt32 = 0
        for offset in 0..<4 {
            value |= UInt32(data[index(cursor + offset)]) << (8 * offset)
        }
        return value
    }

    mutating func u64() throws -> UInt64 {
        try require(8)
        defer { cursor += 8 }
        var value: UInt64 = 0
        for offset in 0..<8 {
            value |= UInt64(data[index(cursor + offset)]) << (8 * offset)
        }
        return value
    }

    /// LEB128. The server refuses anything past 21 bits, so four bytes is already generous.
    mutating func varint() throws -> Int {
        var result = 0
        var shift = 0
        while true {
            let byte = try u8()
            result |= Int(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            guard shift <= 21 else { throw WireError.malformed("varint too long") }
        }
    }

    mutating func bytes(_ count: Int) throws -> Data {
        try require(count)
        defer { cursor += count }
        return data.subdata(in: index(cursor)..<index(cursor + count))
    }

    mutating func string() throws -> String {
        let length = try varint()
        guard length >= 0 else { throw WireError.malformed("negative string length") }
        let raw = try bytes(length)
        // Invalid UTF-8 replaces rather than throws: a mangled name must not kill the session.
        return String(decoding: raw, as: UTF8.self)
    }
}

/// Little-endian writer. Control messages are tiny, so a growing `Data` is plenty.
struct ByteWriter {
    private(set) var data = Data()

    mutating func u8(_ value: UInt8) {
        data.append(value)
    }

    mutating func u16(_ value: UInt16) {
        appendLittleEndian(value)
    }

    mutating func i16(_ value: Int16) {
        appendLittleEndian(UInt16(bitPattern: value))
    }

    mutating func u32(_ value: UInt32) {
        appendLittleEndian(value)
    }

    mutating func u64(_ value: UInt64) {
        appendLittleEndian(value)
    }

    mutating func bytes(_ value: Data) {
        data.append(value)
    }

    mutating func string(_ value: String) {
        let utf8 = Array(value.utf8)
        var remaining = utf8.count
        repeat {
            let byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            u8(remaining == 0 ? byte : byte | 0x80)
        } while remaining != 0
        data.append(contentsOf: utf8)
    }

    private mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { raw in
            data.append(contentsOf: raw)
        }
    }
}

// MARK: - Wire protocol

/// F3P v4, client side. `docs/PROTOCOL.md` is normative; the byte order below was checked
/// against `Proto.kt` and `ControlServer.kt`, which are the shipping peer.
enum Proto {

    static let version: UInt8 = 4
    static let serviceType = "_fone3._tcp"
    static let controlPort: UInt16 = 27183
    static let videoPort: UInt16 = 27184

    // MARK: Message ids

    enum Message: UInt8 {
        // server -> client
        case hello = 0x01
        case authResult = 0x03
        case config = 0x04
        case pong = 0x18
        case stats = 0x20
        case clipboardData = 0x21
        case error = 0x23
        // client -> server
        case auth = 0x02
        case touch = 0x10
        case scroll = 0x11
        case key = 0x12
        case text = 0x13
        case settings = 0x14
        case clipboardGet = 0x15
        case clipboardSet = 0x16
        case ping = 0x17
        case keyframe = 0x19
        case videoTarget = 0x1A
        case nack = 0x1B
        case bitrate = 0x1D
    }

    /// `Codec` values carried by `SETTINGS` and `CONFIG` (`Proto.CODEC_*`).
    enum Codec: UInt8 {
        case h264 = 0
        case hevc = 1
    }

    enum TouchAction: UInt8 {
        case down = 0
        case move = 1
        case up = 2
        case cancel = 3
    }

    /// `PROTOCOL.md` §3. Codes 6…11 may answer `ERROR 3` on a phone that cannot do them.
    enum KeyCode: UInt8, Hashable, CaseIterable {
        case back = 0
        case home = 1
        case recents = 2
        case notifications = 3
        case enter = 4
        case backspace = 5
        case volumeUp = 6
        case volumeDown = 7
        case wake = 8
        case sleep = 9
        case rotate = 10
        case immersive = 11
    }

    enum ErrorCode: UInt8 {
        case versionMismatch = 1
        case authRejected = 2
        case unsupported = 3
        case serverInternal = 4
    }

    static let maxPointers = 10

    // MARK: Typed messages

    /// `HELLO` (0x01). Note there is no bitrate field: the Kotlin writer does not send one.
    /// `rotation` is degrees, so it needs 16 bits: 270 does not fit in a byte.
    struct Hello {
        let version: UInt8
        let serverName: String
        let serial: String
        let pinRequired: Bool
        let challenge: Data
        let videoPort: UInt16
        let screenWidth: UInt16
        let screenHeight: UInt16
        let rotation: UInt16
        let maxFps: UInt8

        init(from reader: inout ByteReader) throws {
            version = try reader.u8()
            serverName = try reader.string()
            serial = try reader.string()
            pinRequired = try reader.u8() & 0x01 == 0x01
            challenge = try reader.bytes(16)
            videoPort = try reader.u16()
            screenWidth = try reader.u16()
            screenHeight = try reader.u16()
            rotation = try reader.u16()
            maxFps = try reader.u8()
        }
    }

    /// `CONFIG` (0x04). Width/height are the encoder's output in display orientation.
    struct Config: Equatable {
        var width: UInt16
        var height: UInt16
        var rotation: UInt16
        var maxFps: UInt8
        var bitrateKbps: UInt32
        var capabilities: Capabilities
        /// The codec the frames actually arriving are encoded with. The phone may have refused
        /// the request (no HEVC encoder), so this is the answer, not the request.
        var codec: Codec

        init(from reader: inout ByteReader) throws {
            width = try reader.u16()
            height = try reader.u16()
            rotation = try reader.u16()
            maxFps = try reader.u8()
            bitrateKbps = try reader.u32()
            capabilities = Capabilities(rawValue: try reader.u32())
            codec = Codec(rawValue: try reader.u8()) ?? .h264
        }
    }

    /// `STATS` (0x20), once per second.
    ///
    /// `skippedFrames` is cumulative: the encoder's dropped-frame count, not a queue depth.
    /// `frameCostMs` is how long the phone spent handing the last access unit to its socket —
    /// fragmentation plus writes — so it measures the phone's delivery cost, not codec time.
    struct Stats: Equatable {
        let framesSent: UInt32
        let bytesSent: UInt32
        let skippedFrames: UInt16
        let frameCostMs: UInt16

        init(from reader: inout ByteReader) throws {
            framesSent = try reader.u32()
            bytesSent = try reader.u32()
            skippedFrames = try reader.u16()
            frameCostMs = try reader.u16()
        }
    }

    /// `PONG` (0x18). `clientTimeMs` is our own monotonic stamp echoed back.
    struct Pong: Equatable {
        let clientTimeMs: UInt64
        let serverFrameId: UInt32
        let frameCostMs: UInt16

        init(from reader: inout ByteReader) throws {
            clientTimeMs = try reader.u64()
            serverFrameId = try reader.u32()
            frameCostMs = try reader.u16()
        }
    }

    /// `ERROR` (0x23).
    struct ErrorMessage {
        let code: UInt8
        let detail: String

        init(from reader: inout ByteReader) throws {
            code = try reader.u8()
            detail = try reader.string()
        }
    }

    struct TouchPointer: Equatable {
        var id: UInt16
        var x: UInt16
        var y: UInt16
    }

    // MARK: Capabilities

    /// Which controls the phone can actually deliver, one bit per control, carried by `CONFIG`.
    ///
    /// The server *declares* this instead of the client discovering it by pressing a control and
    /// reading an `ERROR` string: error detail is prose written for a person, so nothing here may
    /// depend on its wording. `docs/PROTOCOL.md` §3 has the bit table; the phone re-sends `CONFIG`
    /// when a grant arrives or an injector dies, so a control comes back the same way it went away.
    struct Capabilities: Equatable {
        var rawValue: UInt32

        static let touch: UInt32 = 1 << 0
        static let text: UInt32 = 1 << 1

        /// The phone has an HEVC encoder, so a `SETTINGS` asking for HEVC will be honoured.
        static let hevc: UInt32 = 1 << 2

        /// Keys take one bit each, from bit 8 upwards, indexed by `KeyCode`.
        static let keyShift: UInt32 = 8

        static func keyBit(_ code: KeyCode) -> UInt32 {
            1 << (keyShift + UInt32(code.rawValue))
        }

        func has(_ bit: UInt32) -> Bool { rawValue & bit != 0 }

        func supports(_ code: KeyCode) -> Bool { has(Self.keyBit(code)) }
    }

    // MARK: Client -> server builders

    static func auth(clientName: String, clientId: Data, proof: String) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.auth.rawValue)
        writer.string(clientName)
        // Exactly 16 raw bytes, no length prefix (`ControlServer.kt` reads `bytes(16)`).
        writer.bytes(clientIdentityBytes(clientId))
        writer.string(proof)
        return writer.data
    }

    static func touch(action: TouchAction, pointers: [TouchPointer]) -> Data {
        let limited = pointers.prefix(maxPointers)
        var writer = ByteWriter()
        writer.u8(Message.touch.rawValue)
        writer.u8(action.rawValue)
        writer.u8(UInt8(limited.count))
        for pointer in limited {
            writer.u16(pointer.id)
            writer.u16(pointer.x)
            writer.u16(pointer.y)
        }
        return writer.data
    }

    static func scroll(x: UInt16, y: UInt16, dx: Int16, dy: Int16) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.scroll.rawValue)
        writer.u16(x)
        writer.u16(y)
        writer.i16(dx)
        writer.i16(dy)
        return writer.data
    }

    static func key(_ code: KeyCode) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.key.rawValue)
        writer.u8(code.rawValue)
        return writer.data
    }

    static func text(_ value: String) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.text.rawValue)
        writer.string(value)
        return writer.data
    }

    static func settings(
        maxWidth: UInt16,
        maxHeight: UInt16,
        bitrateKbps: UInt32,
        maxFps: UInt8,
        codec: Codec
    ) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.settings.rawValue)
        writer.u16(maxWidth)
        writer.u16(maxHeight)
        writer.u32(bitrateKbps)
        writer.u8(maxFps)
        writer.u8(codec.rawValue)
        return writer.data
    }

    /// `BITRATE` (0x1D): the congestion controller asking the encoder to breathe. Applied with
    /// `MediaCodec.setParameters`, so it costs no keyframe, and clamped by the phone to the
    /// session's own ceiling and a usability floor.
    static func bitrate(kbps: UInt32) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.bitrate.rawValue)
        writer.u32(kbps)
        return writer.data
    }

    static func clipboardSet(_ value: String) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.clipboardSet.rawValue)
        writer.string(value)
        return writer.data
    }

    static func ping(clientTimeMs: UInt64) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.ping.rawValue)
        writer.u64(clientTimeMs)
        return writer.data
    }

    /// `VIDEO_TARGET` (0x1A). An empty `host` means "the address this control connection came
    /// from", which is the only address the server will accept from a non-loopback peer and the
    /// only one a client behind NAT can name without guessing.
    static func videoTarget(host: String = "", port: UInt16) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.videoTarget.rawValue)
        writer.string(host)
        writer.u16(port)
        return writer.data
    }

    /// `NACK` (0x1B): "frame `frameId` arrived without these fragments." The phone answers by
    /// resending exactly those fragments — one LAN round trip instead of a keyframe's encode and
    /// tens of kilobytes.
    static func nack(frameId: UInt32, indices: [UInt16]) -> Data {
        var writer = ByteWriter()
        writer.u8(Message.nack.rawValue)
        writer.u32(frameId)
        writer.u16(UInt16(indices.count))
        for index in indices { writer.u16(index) }
        return writer.data
    }

    static let clipboardGet = Data([Message.clipboardGet.rawValue])
    static let keyframe = Data([Message.keyframe.rawValue])

    /// Clamps a view-space (CGFloat) coordinate into the u16 range the wire uses.
    static func clampCoordinate(_ value: CGFloat) -> UInt16 {
        if !value.isFinite || value <= 0 { return 0 }
        if value >= CGFloat(UInt16.max) { return UInt16.max }
        return UInt16(value.rounded())
    }

    static func clampDelta(_ value: Int) -> Int16 {
        if value > Int(Int16.max) { return Int16.max }
        if value < Int(Int16.min) { return Int16.min }
        return Int16(value)
    }

    private static func clientIdentityBytes(_ id: Data) -> Data {
        if id.count == 16 { return id }
        var padded = Data(id.prefix(16))
        if padded.count < 16 {
            padded.append(Data(repeating: 0, count: 16 - padded.count))
        }
        return padded
    }
}

// MARK: - Video framing

/// One fragment of the video stream (`PROTOCOL.md` §5): a 14-byte header and its payload. UDP
/// datagrams and the TCP stream carry exactly the same framing, so there is one parser for both.
struct VideoDatagram {
    static let magic: UInt16 = 0xF3D0
    static let headerBytes = 14
    static let maxDatagramBytes = 1200
    /// 1200 - 14. The doc's "(1386 max payload)" is a typo; `VideoSender.kt` uses 1186.
    static let maxPayloadBytes = maxDatagramBytes - headerBytes

    struct Flags: OptionSet {
        let rawValue: UInt8
        static let keyframe = Flags(rawValue: 1 << 0)
        static let config = Flags(rawValue: 1 << 1)
        static let aborted = Flags(rawValue: 1 << 2)
    }

    /// The header on its own. A stream has to know how long a fragment is before its payload has
    /// arrived, which is why this is separable from a whole fragment.
    struct Header {
        let flags: Flags
        let frameId: UInt32
        let fragIndex: Int
        let fragCount: Int
        let payloadLength: Int

        /// Nil when the bytes are not a video fragment header (foreign traffic, corruption).
        init?(bytes: Data) {
            guard bytes.count >= VideoDatagram.headerBytes else { return nil }
            var reader = ByteReader(bytes)
            do {
                guard try reader.u16() == VideoDatagram.magic else { return nil }
                guard try reader.u8() == 1 else { return nil }      // type: only VIDEO exists
                flags = Flags(rawValue: try reader.u8())
                frameId = try reader.u32()
                let index = try reader.u16()
                let count = try reader.u16()
                let length = try reader.u16()
                guard count > 0, index < count,
                      length <= VideoDatagram.maxPayloadBytes else { return nil }
                fragIndex = Int(index)
                fragCount = Int(count)
                payloadLength = Int(length)
            } catch {
                return nil
            }
        }
    }

    let header: Header
    let payload: Data

    /// Bytes this fragment occupies on the wire, for the throughput figures.
    var wireBytes: Int { VideoDatagram.headerBytes + payload.count }

    init(header: Header, payload: Data) {
        self.header = header
        self.payload = payload
    }

    /// A whole datagram, as UDP delivers it.
    init?(datagram: Data) {
        guard datagram.count > VideoDatagram.headerBytes,
              datagram.count <= VideoDatagram.maxDatagramBytes,
              let header = Header(bytes: datagram) else { return nil }
        let start = datagram.startIndex + VideoDatagram.headerBytes
        guard datagram.count >= VideoDatagram.headerBytes + header.payloadLength else { return nil }
        self.header = header
        payload = datagram[start ..< start + header.payloadLength]
    }
}
