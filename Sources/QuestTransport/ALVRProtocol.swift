import Foundation

// MARK: - Constants

/// ALVR protocol constants matching ALVR v20+ server expectations.
public enum ALVRConstants {
    /// Control socket port (TCP for control, UDP for discovery).
    public static let controlPort: UInt16 = 9943
    /// Stream socket port (UDP for video/tracking).
    public static let streamPort: UInt16 = 9944
    /// Discovery broadcast magic prefix.
    public static let discoveryMagic: [UInt8] = [0x41, 0x4C, 0x56, 0x52] // "ALVR"
    /// Fixed handshake packet size.
    public static let handshakeSize = 56
    /// Max shard payload (MTU-safe).
    public static let maxShardPayload = 1400
    /// Keepalive interval in seconds.
    public static let keepaliveInterval: TimeInterval = 0.5
    /// Connection timeout in seconds.
    public static let connectionTimeout: TimeInterval = 2.0
    /// mDNS service type for ALVR.
    public static let mdnsServiceType = "_alvr._tcp"
    /// Max FEC shards per video packet.
    public static let maxFECShards = 20
}

// MARK: - Bincode Serialization

/// Minimal bincode-compatible binary writer (little-endian, sequential fields).
public struct BincodeWriter {
    public private(set) var data: Data

    public init(capacity: Int = 256) {
        data = Data(capacity: capacity)
    }

    public mutating func writeU8(_ value: UInt8) {
        data.append(value)
    }

    public mutating func writeU16(_ value: UInt16) {
        var v = value.littleEndian
        data.append(Data(bytes: &v, count: 2))
    }

    public mutating func writeU32(_ value: UInt32) {
        var v = value.littleEndian
        data.append(Data(bytes: &v, count: 4))
    }

    public mutating func writeU64(_ value: UInt64) {
        var v = value.littleEndian
        data.append(Data(bytes: &v, count: 8))
    }

    public mutating func writeI64(_ value: Int64) {
        var v = value.littleEndian
        data.append(Data(bytes: &v, count: 8))
    }

    public mutating func writeF32(_ value: Float) {
        var v = value.bitPattern.littleEndian
        data.append(Data(bytes: &v, count: 4))
    }

    public mutating func writeF64(_ value: Double) {
        var v = value.bitPattern.littleEndian
        data.append(Data(bytes: &v, count: 8))
    }

    public mutating func writeBool(_ value: Bool) {
        data.append(value ? 1 : 0)
    }

    /// Write a length-prefixed byte array (bincode Vec<u8>: u64 length + bytes).
    public mutating func writeBytes(_ bytes: Data) {
        writeU64(UInt64(bytes.count))
        data.append(bytes)
    }

    /// Write a length-prefixed string (bincode String: u64 length + UTF-8 bytes).
    public mutating func writeString(_ string: String) {
        let utf8 = Data(string.utf8)
        writeU64(UInt64(utf8.count))
        data.append(utf8)
    }

    /// Write raw bytes without length prefix.
    public mutating func writeRaw(_ bytes: Data) {
        data.append(bytes)
    }

    /// Write a bincode enum variant tag (u32 index).
    public mutating func writeVariant(_ index: UInt32) {
        writeU32(index)
    }

    /// Write Option<T> discriminant (0 = None, 1 = Some).
    public mutating func writeOptionTag(_ isSome: Bool) {
        writeU8(isSome ? 1 : 0)
    }
}

/// Minimal bincode-compatible binary reader (little-endian, sequential fields).
public struct BincodeReader {
    private let data: Data
    public private(set) var offset: Int

    public var remaining: Int { data.count - offset }
    public var isAtEnd: Bool { offset >= data.count }

    public init(data: Data) {
        self.data = data
        self.offset = 0
    }

    public mutating func readU8() throws -> UInt8 {
        guard offset + 1 <= data.count else { throw BincodeError.unexpectedEnd }
        let value = data[data.startIndex + offset]
        offset += 1
        return value
    }

    public mutating func readU16() throws -> UInt16 {
        guard offset + 2 <= data.count else { throw BincodeError.unexpectedEnd }
        let value = data.withUnsafeBytes { ptr in
            ptr.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
        }
        offset += 2
        return UInt16(littleEndian: value)
    }

    public mutating func readU32() throws -> UInt32 {
        guard offset + 4 <= data.count else { throw BincodeError.unexpectedEnd }
        let value = data.withUnsafeBytes { ptr in
            ptr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
        offset += 4
        return UInt32(littleEndian: value)
    }

    public mutating func readU64() throws -> UInt64 {
        guard offset + 8 <= data.count else { throw BincodeError.unexpectedEnd }
        let value = data.withUnsafeBytes { ptr in
            ptr.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
        }
        offset += 8
        return UInt64(littleEndian: value)
    }

    public mutating func readI64() throws -> Int64 {
        guard offset + 8 <= data.count else { throw BincodeError.unexpectedEnd }
        let value = data.withUnsafeBytes { ptr in
            ptr.loadUnaligned(fromByteOffset: offset, as: Int64.self)
        }
        offset += 8
        return Int64(littleEndian: value)
    }

    public mutating func readF32() throws -> Float {
        let bits = try readU32()
        return Float(bitPattern: bits)
    }

    public mutating func readF64() throws -> Double {
        let bits = try readU64()
        return Double(bitPattern: bits)
    }

    public mutating func readBool() throws -> Bool {
        let byte = try readU8()
        return byte != 0
    }

    /// Read a bincode Vec<u8>: u64 length prefix + bytes.
    public mutating func readBytes() throws -> Data {
        let length = try readU64()
        guard length <= 100_000_000 else { throw BincodeError.invalidLength }
        let count = Int(length)
        guard offset + count <= data.count else { throw BincodeError.unexpectedEnd }
        let bytes = data[data.startIndex + offset ..< data.startIndex + offset + count]
        offset += count
        return Data(bytes)
    }

    /// Read a bincode String: u64 length prefix + UTF-8 bytes.
    public mutating func readString() throws -> String {
        let bytes = try readBytes()
        guard let str = String(data: bytes, encoding: .utf8) else {
            throw BincodeError.invalidString
        }
        return str
    }

    /// Read raw bytes of a specific count (no length prefix).
    public mutating func readRaw(_ count: Int) throws -> Data {
        guard offset + count <= data.count else { throw BincodeError.unexpectedEnd }
        let bytes = data[data.startIndex + offset ..< data.startIndex + offset + count]
        offset += count
        return Data(bytes)
    }

    /// Read a bincode enum variant tag (u32).
    public mutating func readVariant() throws -> UInt32 {
        return try readU32()
    }

    /// Read Option discriminant. Returns true if Some.
    public mutating func readOptionTag() throws -> Bool {
        return try readU8() != 0
    }
}

public enum BincodeError: Error {
    case unexpectedEnd
    case invalidLength
    case invalidString
    case invalidVariant
}

// MARK: - Discovery Packet

/// ALVR client discovery broadcast packet (56 bytes).
/// Sent by Quest client on UDP port 9943.
public struct ALVRDiscoveryPacket {
    /// "ALVR" magic (4 bytes) + 8 zero bytes = 12 byte prefix
    public let protocolID: UInt64
    public let hostname: String  // max 32 bytes, null-padded

    public static func deserialize(from data: Data) -> ALVRDiscoveryPacket? {
        guard data.count >= ALVRConstants.handshakeSize else { return nil }

        // Check "ALVR" magic at offset 0
        guard data[data.startIndex] == 0x41,
              data[data.startIndex + 1] == 0x4C,
              data[data.startIndex + 2] == 0x56,
              data[data.startIndex + 3] == 0x52 else {
            return nil
        }

        // Protocol ID at offset 12 (after 4-byte magic + 8 zero bytes)
        let protocolID = data.withUnsafeBytes { ptr in
            ptr.loadUnaligned(fromByteOffset: 12, as: UInt64.self)
        }

        // Hostname at offset 20, 32 bytes null-padded
        let hostnameData = data[data.startIndex + 20 ..< data.startIndex + 52]
        let hostname = String(data: hostnameData, encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0")) ?? "unknown"

        return ALVRDiscoveryPacket(
            protocolID: UInt64(littleEndian: protocolID),
            hostname: hostname
        )
    }

    /// Build a server discovery response (same 56-byte format).
    public static func serverResponse(protocolID: UInt64, hostname: String) -> Data {
        var data = Data(count: ALVRConstants.handshakeSize)

        // Magic "ALVR"
        data[0] = 0x41; data[1] = 0x4C; data[2] = 0x56; data[3] = 0x52
        // 8 zero bytes (already zeroed)

        // Protocol ID at offset 12
        var pid = protocolID.littleEndian
        data.replaceSubrange(12..<20, with: Data(bytes: &pid, count: 8))

        // Hostname at offset 20, null-padded to 32 bytes
        let hostnameBytes = Array(hostname.utf8.prefix(31))
        data.replaceSubrange(20..<(20 + hostnameBytes.count), with: hostnameBytes)

        return data
    }
}

// MARK: - ALVR Codec

public enum ALVRCodec: UInt8 {
    case h264 = 0
    case hevc = 1
    case av1 = 2
}

// MARK: - Server Control Packets (Server → Client)

/// Control messages sent from server (Mac) to client (Quest) over TCP.
public enum ALVRServerControlPacket {
    /// Tell client to begin streaming.
    case startStream
    /// Server is restarting — client should prepare to reconnect.
    case restarting
    /// Send decoder initialization data (SPS/PPS/VPS).
    case decoderConfig(codec: ALVRCodec, configBuffer: Data)
    /// Keepalive ping.
    case keepAlive
    /// Server time for synchronization.
    case serverTime(UInt64)
    /// Acknowledge an IDR request.
    case videoErrorReport

    /// Bincode-serialize for TCP control socket.
    public func serialize() -> Data {
        var writer = BincodeWriter()
        switch self {
        case .startStream:
            writer.writeVariant(0)
        case .restarting:
            writer.writeVariant(1)
        case .decoderConfig(let codec, let configBuffer):
            writer.writeVariant(2)
            writer.writeU8(codec.rawValue)
            writer.writeBytes(configBuffer)
        case .keepAlive:
            writer.writeVariant(3)
        case .serverTime(let time):
            writer.writeVariant(4)
            writer.writeU64(time)
        case .videoErrorReport:
            writer.writeVariant(5)
        }
        return writer.data
    }
}

// MARK: - Client Control Packets (Client → Server)

/// Control messages sent from client (Quest) to server (Mac) over TCP.
public enum ALVRClientControlPacket {
    case streamReady
    case requestIdr
    case keepAlive
    case battery(deviceID: UInt64, gaugeValue: Float, isPlugged: Bool)
    case playspaceSync(position: SIMD3<Float>, rotation: SIMD4<Float>)
    case unknown(variant: UInt32)

    public static func deserialize(from data: Data) throws -> ALVRClientControlPacket {
        var reader = BincodeReader(data: data)
        let variant = try reader.readVariant()

        switch variant {
        case 0: return .streamReady
        case 1: return .requestIdr
        case 2: return .keepAlive
        case 3:
            let deviceID = try reader.readU64()
            let gaugeValue = try reader.readF32()
            let isPlugged = try reader.readBool()
            return .battery(deviceID: deviceID, gaugeValue: gaugeValue, isPlugged: isPlugged)
        case 4:
            let px = try reader.readF32()
            let py = try reader.readF32()
            let pz = try reader.readF32()
            let rx = try reader.readF32()
            let ry = try reader.readF32()
            let rz = try reader.readF32()
            let rw = try reader.readF32()
            return .playspaceSync(
                position: SIMD3(px, py, pz),
                rotation: SIMD4(rx, ry, rz, rw)
            )
        default:
            return .unknown(variant: variant)
        }
    }
}

// MARK: - Stream Shard Header

/// Header for each UDP shard on the stream socket.
/// A large packet (e.g. video frame) is split into multiple shards,
/// each prefixed with this header.
public struct ALVRStreamShardHeader {
    /// Monotonically increasing packet counter.
    public let packetIndex: UInt32
    /// Which stream this shard belongs to (video=0, tracking=1, audio=2).
    public let streamID: UInt16
    /// Index of this shard within the packet.
    public let shardIndex: UInt32
    /// Total number of shards for this packet.
    public let shardsCount: UInt32

    public static let size = 14  // 4 + 2 + 4 + 4

    public init(packetIndex: UInt32, streamID: UInt16, shardIndex: UInt32, shardsCount: UInt32) {
        self.packetIndex = packetIndex
        self.streamID = streamID
        self.shardIndex = shardIndex
        self.shardsCount = shardsCount
    }

    public func serialize() -> Data {
        var writer = BincodeWriter(capacity: Self.size)
        writer.writeU32(packetIndex)
        writer.writeU16(streamID)
        writer.writeU32(shardIndex)
        writer.writeU32(shardsCount)
        return writer.data
    }

    public static func deserialize(from data: Data) throws -> ALVRStreamShardHeader {
        guard data.count >= size else { throw BincodeError.unexpectedEnd }
        var reader = BincodeReader(data: data)
        return ALVRStreamShardHeader(
            packetIndex: try reader.readU32(),
            streamID: try reader.readU16(),
            shardIndex: try reader.readU32(),
            shardsCount: try reader.readU32()
        )
    }
}

/// Stream IDs for ALVR stream socket.
public enum ALVRStreamID: UInt16 {
    case video = 0
    case tracking = 1
    case audio = 2
    case haptics = 3
}

// MARK: - Video Packet Header

/// Header prepended to video NAL data within stream shards.
/// This goes at the start of the reassembled packet (before NAL units).
public struct ALVRVideoHeader {
    public let timestampNs: UInt64
    public let isIDR: Bool
    public let frameIndex: UInt64

    public static let size = 17  // 8 + 1 + 8

    public init(timestampNs: UInt64, isIDR: Bool, frameIndex: UInt64) {
        self.timestampNs = timestampNs
        self.isIDR = isIDR
        self.frameIndex = frameIndex
    }

    public func serialize() -> Data {
        var writer = BincodeWriter(capacity: Self.size)
        writer.writeU64(timestampNs)
        writer.writeBool(isIDR)
        writer.writeU64(frameIndex)
        return writer.data
    }

    public static func deserialize(from data: Data) throws -> ALVRVideoHeader {
        var reader = BincodeReader(data: data)
        return ALVRVideoHeader(
            timestampNs: try reader.readU64(),
            isIDR: try reader.readBool(),
            frameIndex: try reader.readU64()
        )
    }
}

// MARK: - Tracking Packet

/// ALVR tracking data sent from Quest client to server.
/// Contains head pose, controller states, and timing info.
public struct ALVRTrackingPacket {
    public let targetTimestampNs: UInt64
    public let headPosition: SIMD3<Float>
    public let headOrientation: SIMD4<Float>  // x, y, z, w quaternion
    public let headLinearVelocity: SIMD3<Float>
    public let headAngularVelocity: SIMD3<Float>

    public struct ControllerData {
        public let isActive: Bool
        public let position: SIMD3<Float>
        public let orientation: SIMD4<Float>
        public let linearVelocity: SIMD3<Float>
        public let angularVelocity: SIMD3<Float>
        public let buttonMask: UInt64
        public let triggerValue: Float
        public let gripValue: Float
        public let thumbstickX: Float
        public let thumbstickY: Float
    }

    public let leftController: ControllerData
    public let rightController: ControllerData

    public static func deserialize(from data: Data) throws -> ALVRTrackingPacket {
        var reader = BincodeReader(data: data)

        let targetTimestampNs = try reader.readU64()

        // Head pose
        let hpx = try reader.readF32()
        let hpy = try reader.readF32()
        let hpz = try reader.readF32()
        let hox = try reader.readF32()
        let hoy = try reader.readF32()
        let hoz = try reader.readF32()
        let how = try reader.readF32()

        // Head velocities
        let hlvx = try reader.readF32()
        let hlvy = try reader.readF32()
        let hlvz = try reader.readF32()
        let havx = try reader.readF32()
        let havy = try reader.readF32()
        let havz = try reader.readF32()

        func readController() throws -> ControllerData {
            let isActive = try reader.readBool()
            let px = try reader.readF32()
            let py = try reader.readF32()
            let pz = try reader.readF32()
            let ox = try reader.readF32()
            let oy = try reader.readF32()
            let oz = try reader.readF32()
            let ow = try reader.readF32()
            let lvx = try reader.readF32()
            let lvy = try reader.readF32()
            let lvz = try reader.readF32()
            let avx = try reader.readF32()
            let avy = try reader.readF32()
            let avz = try reader.readF32()
            let buttons = try reader.readU64()
            let trigger = try reader.readF32()
            let grip = try reader.readF32()
            let tx = try reader.readF32()
            let ty = try reader.readF32()
            return ControllerData(
                isActive: isActive,
                position: SIMD3(px, py, pz),
                orientation: SIMD4(ox, oy, oz, ow),
                linearVelocity: SIMD3(lvx, lvy, lvz),
                angularVelocity: SIMD3(avx, avy, avz),
                buttonMask: buttons,
                triggerValue: trigger,
                gripValue: grip,
                thumbstickX: tx,
                thumbstickY: ty
            )
        }

        let left = try readController()
        let right = try readController()

        return ALVRTrackingPacket(
            targetTimestampNs: targetTimestampNs,
            headPosition: SIMD3(hpx, hpy, hpz),
            headOrientation: SIMD4(hox, hoy, hoz, how),
            headLinearVelocity: SIMD3(hlvx, hlvy, hlvz),
            headAngularVelocity: SIMD3(havx, havy, havz),
            leftController: left,
            rightController: right
        )
    }
}

// MARK: - TCP Length-Delimited Framing

/// Wraps a bincode payload in tokio-compatible length-delimited frame.
/// Format: 4-byte big-endian length + payload.
public enum ALVRFraming {
    public static func frame(_ payload: Data) -> Data {
        var framed = Data(capacity: 4 + payload.count)
        var length = UInt32(payload.count).bigEndian
        framed.append(Data(bytes: &length, count: 4))
        framed.append(payload)
        return framed
    }
}

/// Accumulates TCP data and extracts complete length-delimited frames.
public class ALVRFrameAccumulator {
    private var buffer = Data()

    public init() {}

    /// Append received data and extract any complete frames.
    public func append(_ data: Data) -> [Data] {
        buffer.append(data)
        var frames: [Data] = []

        while buffer.count >= 4 {
            let length = buffer.withUnsafeBytes { ptr in
                UInt32(bigEndian: ptr.loadUnaligned(as: UInt32.self))
            }
            let frameSize = 4 + Int(length)
            guard buffer.count >= frameSize else { break }

            let payload = buffer[buffer.startIndex + 4 ..< buffer.startIndex + frameSize]
            frames.append(Data(payload))
            buffer = Data(buffer.suffix(from: buffer.startIndex + frameSize))
        }

        return frames
    }
}
