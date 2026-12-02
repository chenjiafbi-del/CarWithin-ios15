//
//  Protocol.swift
//  DashCastCore
//
//  Single implementation of protocol v1 (see PROTOCOL.md at the repository root).
//  Pure Foundation: no UIKit, no Network, so the same file compiles into both the
//  app target and the broadcast extension target.
//
//  Layout of a media frame (network byte order):
//
//      0       1       2       3
//      +-------+-------+---------------+-----------------------+
//      | 0xD1  | type  |    flags      |  seq (u32 BE)         |
//      +-------+-------+---------------+-----------------------+
//      | pts (u32 BE, ms)              |  len (u32 BE)         |
//      +-------------------------------+-----------------------+
//      | payload ...                                           |
//
import Foundation

// MARK: - Constants

public enum DashCastProtocol {
    /// Protocol version carried by `hello.v`.
    public static let version = 1
    /// LAN WebSocket + HTTP port.
    public static let defaultPort: UInt16 = 8790
    /// Loopback relay port used by the broadcast extension.
    public static let defaultRelayPort: UInt16 = 8791
    /// First byte of every binary media frame.
    public static let frameMagic: UInt8 = 0xD1
    /// Fixed binary header size.
    public static let headerSize = 15
    /// Maximum size of a single text/JSON message (64 KiB).
    public static let maxTextBytes = 64 * 1024
    /// Maximum size of a single binary media frame (8 MiB).
    public static let maxFrameBytes = 8 * 1024 * 1024
    /// Maximum HTTP request header block we are willing to buffer.
    public static let maxHTTPHeaderBytes = 16 * 1024
    /// Bonjour service type (trailing dot form for NetService).
    public static let serviceType = "_dashcast._tcp."
    public static let serviceDomain = "local."
    /// LAN WebSocket endpoint path.
    public static let lanPath = "/ws"
    /// Loopback relay endpoint path.
    public static let relayPath = "/relay"
    /// Heartbeat cadence and timeout (seconds).
    public static let pingInterval: TimeInterval = 5
    public static let pongTimeout: TimeInterval = 15
    /// Audio wire format.
    public static let audioSampleRate = 48_000
    public static let audioChannels = 1
    public static let audioFrameMillis = 20
    /// 20 ms of s16le mono at 48 kHz.
    public static let audioFrameBytes = audioSampleRate / 1000 * audioFrameMillis * 2 * audioChannels
    /// Clients falling further behind than this are dropped rather than ballooning memory.
    public static let maxClientBacklogBytes = 4 * 1024 * 1024
    /// Frames replayed to a late-joining viewer, starting at the last keyframe.
    public static let maxReplayBytes = 4 * 1024 * 1024
}

/// Shared App Group contract between the app and the extension. Every read has a
/// constant fallback because unsigned CI builds carry no usable App Group container.
public enum DashCastDefaults {
    public static let appGroup = "group.com.dashcast.app"
    public static let relayPortKey = "relayPort"
    public static let lanPortKey = "lanPort"
    public static let resolutionKey = "resolution"
    public static let fpsKey = "fps"
    public static let bitrateKey = "bitrateMbps"
    public static let audioKey = "audioEnabled"
    public static let micKey = "micEnabled"
}

// MARK: - Errors

public enum DashCastError: Error, LocalizedError, Equatable {
    case truncated(expected: Int, actual: Int)
    case badMagic(UInt8)
    case lengthMismatch(expected: Int, actual: Int)
    case frameTooLarge(Int)
    case textTooLarge(Int)
    case malformedHTTP(String)
    case invalidHandshake(String)
    case unsupportedFrame(String)
    case invalidMessage(String)

    public var errorDescription: String? {
        switch self {
        case .truncated(let expected, let actual):
            return "truncated data: expected \(expected) bytes, got \(actual)"
        case .badMagic(let value):
            return String(format: "bad frame magic 0x%02X", value)
        case .lengthMismatch(let expected, let actual):
            return "frame length mismatch: header says \(expected), body has \(actual)"
        case .frameTooLarge(let size):
            return "media frame too large: \(size) bytes"
        case .textTooLarge(let size):
            return "text message too large: \(size) bytes"
        case .malformedHTTP(let reason):
            return "malformed HTTP request: \(reason)"
        case .invalidHandshake(let reason):
            return "invalid WebSocket handshake: \(reason)"
        case .unsupportedFrame(let reason):
            return "unsupported WebSocket frame: \(reason)"
        case .invalidMessage(let reason):
            return "invalid control message: \(reason)"
        }
    }
}

// MARK: - Byte helpers

extension Data {
    /// Appends a big-endian 32-bit integer.
    mutating func appendBE32(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    /// Appends a big-endian 16-bit integer.
    mutating func appendBE16(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    /// Reads a big-endian 32-bit integer at a byte offset, or nil when out of bounds.
    func be32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        let base = startIndex + offset
        return (UInt32(self[base]) << 24)
            | (UInt32(self[base + 1]) << 16)
            | (UInt32(self[base + 2]) << 8)
            | UInt32(self[base + 3])
    }

    /// Reads a big-endian 16-bit integer at a byte offset, or nil when out of bounds.
    func be16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        let base = startIndex + offset
        return (UInt16(self[base]) << 8) | UInt16(self[base + 1])
    }

    /// Normalises a Data slice into a fresh zero-based Data value.
    func zeroBased() -> Data { Data(self) }
}

// MARK: - Media frame

public enum MediaKind: UInt8, Codable, CaseIterable {
    case video = 1
    case audio = 2

    public var name: String { self == .video ? "video" : "audio" }
}

public struct FrameFlags: OptionSet, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// bit0: payload starts with an IDR slice (video only).
    public static let keyframe = FrameFlags(rawValue: 1 << 0)
    /// bit1: payload begins with a 4-byte length followed by the avcC record.
    public static let configInline = FrameFlags(rawValue: 1 << 1)
    /// bit2: reserved for HEVC (must stay 0 for protocol v1).
    public static let hevc = FrameFlags(rawValue: 1 << 2)
}

public struct FrameHeader: Equatable {
    public var kind: MediaKind
    public var flags: FrameFlags
    public var seq: UInt32
    public var ptsMillis: UInt32
    public var payloadLength: UInt32

    public init(kind: MediaKind, flags: FrameFlags = [], seq: UInt32, ptsMillis: UInt32, payloadLength: UInt32) {
        self.kind = kind
        self.flags = flags
        self.seq = seq
        self.ptsMillis = ptsMillis
        self.payloadLength = payloadLength
    }

    public var isKeyframe: Bool { flags.contains(.keyframe) }

    /// Encodes the 12-byte header. `payloadLength` is taken from the stored value.
    public func encoded() -> Data {
        var data = Data(capacity: DashCastProtocol.headerSize)
        data.append(DashCastProtocol.frameMagic)
        data.append(kind.rawValue)
        data.append(flags.rawValue)
        data.appendBE32(seq)
        data.appendBE32(ptsMillis)
        data.appendBE32(payloadLength)
        return data
    }

    /// Decodes the 12-byte header. Throws when the magic byte or the media type is invalid.
    public static func decode(_ data: Data) throws -> FrameHeader {
        guard data.count >= DashCastProtocol.headerSize else {
            throw DashCastError.truncated(expected: DashCastProtocol.headerSize, actual: data.count)
        }
        let base = data.startIndex
        let magic = data[base]
        guard magic == DashCastProtocol.frameMagic else { throw DashCastError.badMagic(magic) }
        let rawType = data[base + 1]
        guard let kind = MediaKind(rawValue: rawType) else {
            throw DashCastError.unsupportedFrame("media type \(rawType)")
        }
        guard let seq = data.be32(at: 3),
              let pts = data.be32(at: 7),
              let length = data.be32(at: 11) else {
            throw DashCastError.truncated(expected: DashCastProtocol.headerSize, actual: data.count)
        }
        return FrameHeader(kind: kind, flags: FrameFlags(rawValue: data[base + 2]), seq: seq, ptsMillis: pts, payloadLength: length)
    }
}

public struct MediaFrame: Equatable {
    public var header: FrameHeader
    public var payload: Data

    public init(kind: MediaKind, flags: FrameFlags = [], seq: UInt32, ptsMillis: UInt32, payload: Data) {
        self.header = FrameHeader(kind: kind, flags: flags, seq: seq, ptsMillis: ptsMillis, payloadLength: UInt32(payload.count))
        self.payload = payload
    }

    public init(header: FrameHeader, payload: Data) {
        self.header = FrameHeader(kind: header.kind, flags: header.flags, seq: header.seq,
                                  ptsMillis: header.ptsMillis, payloadLength: UInt32(payload.count))
        self.payload = payload
    }

    public var kind: MediaKind { header.kind }
    public var isKeyframe: Bool { header.isKeyframe }

    /// Header + payload, with the length field recomputed from the payload.
    public func encoded() throws -> Data {
        guard payload.count <= DashCastProtocol.maxFrameBytes else {
            throw DashCastError.frameTooLarge(payload.count)
        }
        var data = Data(capacity: DashCastProtocol.headerSize + payload.count)
        data.append(header.encoded())
        data.append(payload)
        return data
    }

    /// Decodes a complete frame; the payload length must match the remaining bytes exactly.
    public static func decode(_ data: Data) throws -> MediaFrame {
        let header = try FrameHeader.decode(data)
        let body = data.count - DashCastProtocol.headerSize
        guard Int(header.payloadLength) == body else {
            throw DashCastError.lengthMismatch(expected: Int(header.payloadLength), actual: body)
        }
        guard header.payloadLength <= UInt32(DashCastProtocol.maxFrameBytes) else {
            throw DashCastError.frameTooLarge(Int(header.payloadLength))
        }
        let start = data.startIndex + DashCastProtocol.headerSize
        return MediaFrame(header: header, payload: Data(data[start..<data.endIndex]))
    }
}

/// Incremental parser for a byte stream of media frames (loopback relay, tests).
public struct MediaFrameDecoder {
    private var buffer = Data()
    private var offset = 0
    private let maximumPayload: Int

    public init(maximumPayload: Int = DashCastProtocol.maxFrameBytes) {
        self.maximumPayload = maximumPayload
    }

    public var bufferedBytes: Int { buffer.count - offset }

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// Returns the next complete frame, nil when more bytes are needed.
    public mutating func next() throws -> MediaFrame? {
        let available = buffer.count - offset
        guard available >= DashCastProtocol.headerSize else { return nil }
        let start = buffer.startIndex + offset
        let headerData = Data(buffer[start..<(start + DashCastProtocol.headerSize)])
        let header = try FrameHeader.decode(headerData)
        guard header.payloadLength <= UInt32(maximumPayload) else {
            throw DashCastError.frameTooLarge(Int(header.payloadLength))
        }
        let total = DashCastProtocol.headerSize + Int(header.payloadLength)
        guard available >= total else { return nil }
        let payload = Data(buffer[(start + DashCastProtocol.headerSize)..<(start + total)])
        offset += total
        compact()
        return MediaFrame(header: header, payload: payload)
    }

    private mutating func compact() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset > 256 * 1024 {
            buffer.removeSubrange(0..<offset)
            offset = 0
        }
    }
}

// MARK: - JSON control messages

public struct ScreenInfo: Codable, Equatable {
    public var w: Int
    public var h: Int
    public var scale: Double

    public init(w: Int, h: Int, scale: Double = 1) {
        self.w = w
        self.h = h
        self.scale = scale
    }
}

public struct AudioInfo: Codable, Equatable {
    public var codec: String
    public var rate: Int
    public var channels: Int

    public init(codec: String = "pcm-s16le", rate: Int = DashCastProtocol.audioSampleRate, channels: Int = DashCastProtocol.audioChannels) {
        self.codec = codec
        self.rate = rate
        self.channels = channels
    }
}

public struct HelloMessage: Codable, Equatable {
    public var type: String
    public var v: Int
    public var name: String
    public var screen: ScreenInfo
    public var fps: Int
    public var codec: [String]
    public var audio: AudioInfo?
    public var features: [String]

    public init(v: Int = DashCastProtocol.version, name: String, screen: ScreenInfo, fps: Int,
                codec: [String] = ["h264"], audio: AudioInfo? = nil, features: [String] = []) {
        self.type = "hello"
        self.v = v
        self.name = name
        self.screen = screen
        self.fps = fps
        self.codec = codec
        self.audio = audio
        self.features = features
    }
}

/// Browser → host handshake, produced by the receiver page's sendHello().
/// The page introduces its screen and decoder capabilities before the host
/// streams anything, so the host can pick a matching profile.
public struct ClientHelloMessage: Codable, Equatable {
    public struct Screen: Codable, Equatable {
        public var w: Double
        public var h: Double
        public var scale: Double?

        public init(w: Double, h: Double, scale: Double? = nil) {
            self.w = w
            self.h = h
            self.scale = scale
        }
    }

    public var type: String
    public var v: Int
    public var ua: String?
    public var screen: Screen
    public var codec: [String]
    public var audio: Bool?
    public var features: [String]?

    public init(v: Int = DashCastProtocol.version, ua: String? = nil, screen: Screen,
                codec: [String] = ["h264"], audio: Bool? = nil, features: [String]? = nil) {
        self.type = "hello"
        self.v = v
        self.ua = ua
        self.screen = screen
        self.codec = codec
        self.audio = audio
        self.features = features
    }
}

public struct ReadyMessage: Codable, Equatable {
    public var type: String
    public var codec: String
    public var audio: Bool
    public var maxFrameBytes: Int

    public init(codec: String = "h264", audio: Bool = true, maxFrameBytes: Int = 4 * 1024 * 1024) {
        self.type = "ready"
        self.codec = codec
        self.audio = audio
        self.maxFrameBytes = maxFrameBytes
    }
}

public struct ConfigMessage: Codable, Equatable {
    public var type: String
    public var codec: String
    /// base64 SPS NAL units concatenated with 4-byte lengths (kept for clients that want NALs).
    public var sps: String
    /// base64 PPS NAL units concatenated with 4-byte lengths.
    public var pps: String
    /// base64 avcC record (PROTOCOL.md section 5).
    public var avcC: String

    public init(codec: String = "h264", sps: Data, pps: Data, avcC: Data) {
        self.type = "config"
        self.codec = codec
        self.sps = sps.base64EncodedString()
        self.pps = pps.base64EncodedString()
        self.avcC = avcC.base64EncodedString()
    }

    public var spsData: Data? { Data(base64Encoded: sps) }
    public var ppsData: Data? { Data(base64Encoded: pps) }
    public var avcCData: Data? { Data(base64Encoded: avcC) }

    /// Codec string for WebCodecs/MSE, e.g. "avc1.42E01E".
    public var codecString: String? { avcCData.flatMap { AVCC.codecString(avcC: $0) } }
}

public struct FormatMessage: Codable, Equatable {
    public var type: String
    public var w: Int
    public var h: Int
    public var fps: Int
    public var codec: String
    public var bitrate: Int
    /// DashCast extension: display rotation in degrees (0/90/180/270). Browser may ignore it.
    public var rot: Int?

    public init(w: Int, h: Int, fps: Int, codec: String = "h264", bitrate: Int, rotation: Int = 0) {
        self.type = "format"
        self.w = w
        self.h = h
        self.fps = fps
        self.codec = codec
        self.bitrate = bitrate
        self.rot = rotation
    }
}

public enum StatusLevel: String, Codable, CaseIterable {
    case info
    case warn
    case error
}

public struct StatusMessage: Codable, Equatable {
    public var type: String
    public var level: String
    public var text: String
    public var code: String

    public init(level: StatusLevel = .info, text: String, code: String) {
        self.type = "status"
        self.level = level.rawValue
        self.text = text
        self.code = code
    }

    public var levelValue: StatusLevel { StatusLevel(rawValue: level) ?? .info }
}

public struct EndMessage: Codable, Equatable {
    public var type: String
    public var reason: String

    public init(reason: String) {
        self.type = "end"
        self.reason = reason
    }
}

public struct PingMessage: Codable, Equatable {
    public var type: String
    public var t: Int

    public init(t: Int) {
        self.type = "ping"
        self.t = t
    }
}

public struct PongMessage: Codable, Equatable {
    public var type: String
    public var t: Int

    public init(t: Int) {
        self.type = "pong"
        self.t = t
    }
}

public struct StatsMessage: Codable, Equatable {
    public var type: String
    public var fps: Double
    public var kbps: Double
    public var rttMs: Double
    public var dropped: Int

    public init(fps: Double, kbps: Double, rttMs: Double, dropped: Int) {
        self.type = "stats"
        self.fps = fps
        self.kbps = kbps
        self.rttMs = rttMs
        self.dropped = dropped
    }
}

public struct QualityMessage: Codable, Equatable {
    public var type: String
    public var maxKbps: Int
    public var maxFps: Int

    public init(maxKbps: Int, maxFps: Int) {
        self.type = "quality"
        self.maxKbps = maxKbps
        self.maxFps = maxFps
    }
}

/// Browser → host: mute/unmute playback. Host forwards it to the extension so
/// captured audio stops before it costs any uplink bandwidth.
public struct AudioControlMessage: Codable, Equatable {
    public var type: String
    public var enabled: Bool

    public init(enabled: Bool) {
        self.type = "audio"
        self.enabled = enabled
    }
}

public struct ErrorMessage: Codable, Equatable {
    public var type: String
    public var text: String

    public init(text: String) {
        self.type = "error"
        self.text = text
    }
}

public struct KeyframeMessage: Codable, Equatable {
    public var type: String
    public init() { self.type = "keyframe" }
}

/// Fully typed control message, routed by the `type` field.
public enum ControlMessage: Equatable {
    case hello(HelloMessage)
    case ready(ReadyMessage)
    case config(ConfigMessage)
    case format(FormatMessage)
    case status(StatusMessage)
    case end(EndMessage)
    case ping(PingMessage)
    case pong(PongMessage)
    case stats(StatsMessage)
    case keyframe
    case quality(QualityMessage)
    case error(ErrorMessage)

    private struct Envelope: Codable { var type: String }

    public var type: String {
        switch self {
        case .hello: return "hello"
        case .ready: return "ready"
        case .config: return "config"
        case .format: return "format"
        case .status: return "status"
        case .end: return "end"
        case .ping: return "ping"
        case .pong: return "pong"
        case .stats: return "stats"
        case .keyframe: return "keyframe"
        case .quality: return "quality"
        case .error: return "error"
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = []
        switch self {
        case .hello(let message): return try encoder.encode(message)
        case .ready(let message): return try encoder.encode(message)
        case .config(let message): return try encoder.encode(message)
        case .format(let message): return try encoder.encode(message)
        case .status(let message): return try encoder.encode(message)
        case .end(let message): return try encoder.encode(message)
        case .ping(let message): return try encoder.encode(message)
        case .pong(let message): return try encoder.encode(message)
        case .stats(let message): return try encoder.encode(message)
        case .keyframe: return try encoder.encode(KeyframeMessage())
        case .quality(let message): return try encoder.encode(message)
        case .error(let message): return try encoder.encode(message)
        }
    }

    public static func decode(_ data: Data, maximumBytes: Int = DashCastProtocol.maxTextBytes) throws -> ControlMessage {
        guard data.count <= maximumBytes else { throw DashCastError.textTooLarge(data.count) }
        let decoder = JSONDecoder()
        let envelope: Envelope
        do {
            envelope = try decoder.decode(Envelope.self, from: data)
        } catch {
            throw DashCastError.invalidMessage("payload is not a JSON object with a string type")
        }
        do {
            switch envelope.type {
            case "hello": return .hello(try decoder.decode(HelloMessage.self, from: data))
            case "ready": return .ready(try decoder.decode(ReadyMessage.self, from: data))
            case "config": return .config(try decoder.decode(ConfigMessage.self, from: data))
            case "format": return .format(try decoder.decode(FormatMessage.self, from: data))
            case "status": return .status(try decoder.decode(StatusMessage.self, from: data))
            case "end": return .end(try decoder.decode(EndMessage.self, from: data))
            case "ping": return .ping(try decoder.decode(PingMessage.self, from: data))
            case "pong": return .pong(try decoder.decode(PongMessage.self, from: data))
            case "stats": return .stats(try decoder.decode(StatsMessage.self, from: data))
            case "keyframe": return .keyframe
            case "quality": return .quality(try decoder.decode(QualityMessage.self, from: data))
            case "error": return .error(try decoder.decode(ErrorMessage.self, from: data))
            default: throw DashCastError.invalidMessage("unknown type \"\(envelope.type)\"")
            }
        } catch let error as DashCastError {
            throw error
        } catch {
            throw DashCastError.invalidMessage("\(envelope.type): \(error.localizedDescription)")
        }
    }
}

// MARK: - AVCC helpers

public enum AVCC {
    /// Splits a length-prefixed AVCC access unit into raw NAL units (no start codes).
    public static func nalUnits(from data: Data) throws -> [Data] {
        var units: [Data] = []
        var offset = 0
        while offset < data.count {
            guard let length = data.be32(at: offset) else {
                throw DashCastError.truncated(expected: offset + 4, actual: data.count)
            }
            let start = offset + 4
            let end = start + Int(length)
            guard length > 0, end <= data.count else {
                throw DashCastError.lengthMismatch(expected: end, actual: data.count)
            }
            units.append(Data(data[(data.startIndex + start)..<(data.startIndex + end)]))
            offset = end
        }
        return units
    }

    /// Joins raw NAL units with 4-byte big-endian lengths.
    public static func lengthPrefixed(_ units: [Data]) -> Data {
        var data = Data()
        for unit in units where !unit.isEmpty {
            data.appendBE32(UInt32(unit.count))
            data.append(unit)
        }
        return data
    }

    /// True when any NAL unit in the access unit is an IDR slice (type 5).
    public static func isKeyframe(_ accessUnit: Data) -> Bool {
        guard let units = try? nalUnits(from: accessUnit) else { return false }
        return units.contains { unit in
            guard let first = unit.first else { return false }
            return (first & 0x1F) == 5
        }
    }

    /// NAL unit types present in the access unit, in wire order.
    public static func nalTypes(_ accessUnit: Data) -> [UInt8] {
        guard let units = try? nalUnits(from: accessUnit) else { return [] }
        return units.compactMap { $0.first.map { $0 & 0x1F } }
    }

    /// Builds a standard avcC record from SPS and PPS NAL units (PROTOCOL.md section 5).
    public static func avcC(sps: [Data], pps: [Data]) -> Data {
        let spsList = sps.filter { !$0.isEmpty }
        let ppsList = pps.filter { !$0.isEmpty }
        guard let firstSPS = spsList.first, firstSPS.count >= 4 else { return Data() }
        var data = Data()
        data.append(1)
        data.append(firstSPS[firstSPS.startIndex + 1]) // profile
        data.append(firstSPS[firstSPS.startIndex + 2]) // profile compatibility
        data.append(firstSPS[firstSPS.startIndex + 3]) // level
        data.append(0xFF)                              // 4-byte NAL lengths + reserved bits
        data.append(UInt8(0xE0 | (spsList.count & 0x1F)))
        for unit in spsList {
            data.appendBE16(UInt16(unit.count))
            data.append(unit)
        }
        data.append(UInt8(ppsList.count & 0xFF))
        for unit in ppsList {
            data.appendBE16(UInt16(unit.count))
            data.append(unit)
        }
        return data
    }

    /// Convenience for a single SPS/PPS pair.
    public static func avcC(sps: Data, pps: Data) -> Data {
        avcC(sps: [sps], pps: [pps])
    }

    /// Extracts (sps, pps) NAL unit lists from an avcC record.
    public static func parameterSets(avcC data: Data) -> (sps: [Data], pps: [Data])? {
        guard data.count >= 7, data[data.startIndex] == 1 else { return nil }
        var offset = 5
        guard let spsCount = data.byte(at: offset) else { return nil }
        offset += 1
        var sps: [Data] = []
        for _ in 0..<(spsCount & 0x1F) {
            guard let length = data.be16(at: offset) else { return nil }
            offset += 2
            guard offset + Int(length) <= data.count else { return nil }
            sps.append(Data(data[(data.startIndex + offset)..<(data.startIndex + offset + Int(length))]))
            offset += Int(length)
        }
        guard let ppsCount = data.byte(at: offset) else { return nil }
        offset += 1
        var pps: [Data] = []
        for _ in 0..<Int(ppsCount) {
            guard let length = data.be16(at: offset) else { return nil }
            offset += 2
            guard offset + Int(length) <= data.count else { return nil }
            pps.append(Data(data[(data.startIndex + offset)..<(data.startIndex + offset + Int(length))]))
            offset += Int(length)
        }
        return (sps, pps)
    }

    /// "avc1.PPCCLL" codec string from the profile/compat/level bytes of an avcC record.
    public static func codecString(avcC data: Data) -> String? {
        guard data.count >= 4, data[data.startIndex] == 1 else { return nil }
        let profile = data[data.startIndex + 1]
        let compat = data[data.startIndex + 2]
        let level = data[data.startIndex + 3]
        return String(format: "avc1.%02X%02X%02X", profile, compat, level)
    }

    /// Converts an Annex-B byte stream (start codes) into length-prefixed AVCC.
    public static func lengthPrefixed(annexB data: Data) -> Data? {
        let bytes = [UInt8](data)
        var starts: [(index: Int, length: Int)] = []
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0 {
                if bytes[index + 2] == 1 {
                    starts.append((index, 3)); index += 3; continue
                }
                if index + 3 < bytes.count, bytes[index + 2] == 0, bytes[index + 3] == 1 {
                    starts.append((index, 4)); index += 4; continue
                }
            }
            index += 1
        }
        guard !starts.isEmpty else { return nil }
        var units: [Data] = []
        for (position, start) in starts.enumerated() {
            let begin = start.index + start.length
            let end = position + 1 < starts.count ? starts[position + 1].index : bytes.count
            guard end > begin else { continue }
            units.append(Data(bytes[begin..<end]))
        }
        return lengthPrefixed(units)
    }
}

extension Data {
    /// Single byte at an offset, nil when out of bounds.
    func byte(at offset: Int) -> UInt8? {
        guard offset >= 0, offset < count else { return nil }
        return self[startIndex + offset]
    }
}

// MARK: - SHA-1 (WebSocket accept key only)

public enum SHA1 {
    public static func hash(_ data: Data) -> Data {
        var h0: UInt32 = 0x67452301
        var h1: UInt32 = 0xEFCDAB89
        var h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476
        var h4: UInt32 = 0xC3D2E1F0

        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
        }

        var w = [UInt32](repeating: 0, count: 80)
        var chunk = 0
        while chunk < message.count {
            for i in 0..<16 {
                let base = chunk + i * 4
                w[i] = (UInt32(message[base]) << 24)
                    | (UInt32(message[base + 1]) << 16)
                    | (UInt32(message[base + 2]) << 8)
                    | UInt32(message[base + 3])
            }
            for i in 16..<80 {
                let value = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = (value << 1) | (value >> 31)
            }
            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20: f = (b & c) | ((~b) & d); k = 0x5A827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let temp = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
                e = d
                d = c
                c = (b << 30) | (b >> 2)
                b = a
                a = temp
            }
            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            chunk += 64
        }

        var digest = Data(capacity: 20)
        for value in [h0, h1, h2, h3, h4] {
            digest.append(UInt8((value >> 24) & 0xFF))
            digest.append(UInt8((value >> 16) & 0xFF))
            digest.append(UInt8((value >> 8) & 0xFF))
            digest.append(UInt8(value & 0xFF))
        }
        return digest
    }
}

// MARK: - WebSocket framing

public enum WSOpcode: UInt8 {
    case continuation = 0
    case text = 1
    case binary = 2
    case close = 8
    case ping = 9
    case pong = 10

    public var isControl: Bool { rawValue >= 8 }
}

public struct WebSocketFrame: Equatable {
    public var fin: Bool
    public var opcode: WSOpcode
    public var payload: Data

    public init(fin: Bool = true, opcode: WSOpcode, payload: Data = Data()) {
        self.fin = fin
        self.opcode = opcode
        self.payload = payload
    }

    /// Encodes a single unfragmented frame. Clients must set `mask` to true.
    public func encoded(mask: Bool = false) -> Data {
        var data = Data()
        data.append((fin ? 0x80 : 0x00) | opcode.rawValue)
        let count = payload.count
        let maskBit: UInt8 = mask ? 0x80 : 0x00
        if count < 126 {
            data.append(maskBit | UInt8(count))
        } else if count <= 65_535 {
            data.append(maskBit | 126)
            data.appendBE16(UInt16(count))
        } else {
            data.append(maskBit | 127)
            var value = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                data.append(UInt8((value >> UInt64(shift)) & 0xFF))
            }
            value = 0
        }
        if mask {
            var generator = SystemRandomNumberGenerator()
            let key = UInt32.random(in: 0...UInt32.max, using: &generator)
            let maskBytes = [UInt8((key >> 24) & 0xFF), UInt8((key >> 16) & 0xFF), UInt8((key >> 8) & 0xFF), UInt8(key & 0xFF)]
            data.append(contentsOf: maskBytes)
            var masked = [UInt8](payload)
            for index in masked.indices { masked[index] ^= maskBytes[index & 3] }
            data.append(contentsOf: masked)
        } else {
            data.append(payload)
        }
        return data
    }
}

/// Incremental WebSocket frame parser. Server side requires masked client frames.
public struct WebSocketFrameDecoder {
    private var buffer = Data()
    private var offset = 0
    private let requireMask: Bool
    private let maximumPayload: Int

    public init(requireMask: Bool = true, maximumPayload: Int = DashCastProtocol.maxFrameBytes) {
        self.requireMask = requireMask
        self.maximumPayload = maximumPayload
    }

    public var bufferedBytes: Int { buffer.count - offset }

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// Returns the next complete frame, nil when more bytes are needed.
    public mutating func next() throws -> WebSocketFrame? {
        let available = buffer.count - offset
        guard available >= 2 else { return nil }
        let start = buffer.startIndex + offset
        let first = buffer[start]
        let second = buffer[start + 1]
        guard first & 0x80 != 0 else { throw DashCastError.unsupportedFrame("fragmented message") }
        guard first & 0x70 == 0 else { throw DashCastError.unsupportedFrame("reserved bits set") }
        guard let opcode = WSOpcode(rawValue: first & 0x0F) else {
            throw DashCastError.unsupportedFrame("opcode \(first & 0x0F)")
        }
        let masked = second & 0x80 != 0
        if requireMask && !masked { throw DashCastError.unsupportedFrame("client frame is not masked") }
        var cursor = 2
        var length = Int(second & 0x7F)
        if length == 126 {
            guard available >= 4 else { return nil }
            length = Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            cursor = 4
        } else if length == 127 {
            guard available >= 10 else { return nil }
            var value: UInt64 = 0
            for index in 2..<10 { value = (value << 8) | UInt64(buffer[start + index]) }
            guard value <= UInt64(maximumPayload) else { throw DashCastError.frameTooLarge(Int(value)) }
            length = Int(value)
            cursor = 10
        }
        guard length <= maximumPayload else { throw DashCastError.frameTooLarge(length) }
        if opcode.isControl && (length > 125 || !(first & 0x80 != 0)) {
            throw DashCastError.unsupportedFrame("invalid control frame")
        }
        let maskBytes = 4
        let needed = cursor + (masked ? maskBytes : 0) + length
        guard available >= needed else { return nil }
        var payload = Data(buffer[(start + cursor + (masked ? maskBytes : 0))..<(start + needed)])
        if masked {
            let key = [buffer[start + cursor], buffer[start + cursor + 1], buffer[start + cursor + 2], buffer[start + cursor + 3]]
            payload.withUnsafeMutableBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for index in 0..<length { base[index] ^= key[index & 3] }
            }
        }
        offset += needed
        compact()
        return WebSocketFrame(fin: true, opcode: opcode, payload: payload)
    }

    private mutating func compact() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset > 256 * 1024 {
            buffer.removeSubrange(0..<offset)
            offset = 0
        }
    }
}

public enum WebSocketHandshake {
    /// RFC 6455 accept value for a Sec-WebSocket-Key.
    public static func acceptValue(for key: String) -> String {
        let digest = SHA1.hash(Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return digest.base64EncodedString()
    }

    /// Accept value when the request is a valid RFC 6455 upgrade, nil otherwise.
    public static func accept(for request: HTTPRequest) -> String? {
        guard request.method == "GET" else { return nil }
        guard request.header("upgrade")?.lowercased() == "websocket" else { return nil }
        guard let connection = request.header("connection")?.lowercased(),
              connection.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains("upgrade") else {
            return nil
        }
        guard request.header("sec-websocket-version") == "13" else { return nil }
        guard let key = request.header("sec-websocket-key"),
              let raw = Data(base64Encoded: key), raw.count == 16 else {
            return nil
        }
        return acceptValue(for: key)
    }

    /// Complete 101 response for a valid upgrade request.
    public static func response(for request: HTTPRequest) -> Data? {
        guard let accept = accept(for: request) else { return nil }
        let text = "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n"
            + "\r\n"
        return Data(text.utf8)
    }

    /// Close frame payload: 2-byte code plus optional UTF-8 reason.
    public static func closePayload(code: UInt16, reason: String = "") -> Data {
        var data = Data()
        data.appendBE16(code)
        data.append(Data(reason.utf8).prefix(123))
        return data
    }

    public static func parseClosePayload(_ payload: Data) -> (code: UInt16, reason: String) {
        guard payload.count >= 2, let code = payload.be16(at: 0) else { return (1005, "") }
        let reason = String(decoding: payload.dropFirst(2), as: UTF8.self)
        return (code, reason)
    }
}

// MARK: - HTTP request parsing / response building

public struct HTTPRequest: Equatable {
    public var method: String
    public var path: String
    public var query: String
    public var version: String
    /// Header names are lowercased; values are trimmed.
    public var headers: [String: String]

    public init(method: String, path: String, query: String = "", version: String = "HTTP/1.1", headers: [String: String] = [:]) {
        self.method = method
        self.path = path
        self.query = query
        self.version = version
        self.headers = headers
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

public enum HTTPRequestParser {
    /// Parses one request header block. Returns nil while the block is incomplete.
    /// `consumed` counts header bytes only; any extra bytes belong to the next protocol layer.
    public static func parse(_ buffer: Data,
                             maximumHeaderBytes: Int = DashCastProtocol.maxHTTPHeaderBytes) throws -> (request: HTTPRequest, consumed: Int)? {
        let terminator = Data([13, 10, 13, 10])
        guard let range = buffer.range(of: terminator) else {
            if buffer.count > maximumHeaderBytes { throw DashCastError.malformedHTTP("header block exceeds \(maximumHeaderBytes) bytes") }
            return nil
        }
        let headerLength = range.lowerBound - buffer.startIndex
        guard headerLength <= maximumHeaderBytes else {
            throw DashCastError.malformedHTTP("header block exceeds \(maximumHeaderBytes) bytes")
        }
        let headerData = Data(buffer[buffer.startIndex..<range.lowerBound])
        guard let text = String(data: headerData, encoding: .utf8) else {
            throw DashCastError.malformedHTTP("header is not UTF-8")
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw DashCastError.malformedHTTP("missing request line")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            throw DashCastError.malformedHTTP("bad request line \"\(requestLine)\"")
        }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = parts.count > 2 ? String(parts[2]) : "HTTP/1.1"
        guard version.hasPrefix("HTTP/1.") else {
            throw DashCastError.malformedHTTP("unsupported version \"\(version)\"")
        }
        var path = target
        var query = ""
        if let mark = target.firstIndex(of: "?") {
            path = String(target[..<mark])
            query = String(target[target.index(after: mark)...])
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            if let existing = headers[name] { headers[name] = existing + ", " + value } else { headers[name] = value }
        }
        let request = HTTPRequest(method: method, path: path, query: query, version: version, headers: headers)
        return (request, range.upperBound - buffer.startIndex)
    }
}

public enum HTTPResponse {
    /// Builds a complete HTTP/1.1 response with a Content-Length and no caching.
    public static func make(status: String, contentType: String?, body: Data,
                            extraHeaders: [String: String] = [:], keepAlive: Bool = false) -> Data {
        var head = "HTTP/1.1 \(status)\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        for (key, value) in extraHeaders { head += "\(key): \(value)\r\n" }
        head += keepAlive ? "Connection: keep-alive\r\n" : "Connection: close\r\n"
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    public static func text(_ status: String, _ message: String) -> Data {
        make(status: status, contentType: "text/plain; charset=utf-8", body: Data(message.utf8))
    }

    public static func json(_ object: [String: Any], status: String = "200 OK") -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return make(status: status, contentType: "application/json; charset=utf-8", body: body)
    }

    /// Minimal MIME map for the bundled receiver assets.
    public static func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "wasm": return "application/wasm"
        case "txt", "md": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }
}