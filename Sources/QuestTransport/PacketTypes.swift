import Foundation

// MARK: - Wire Protocol

/// Magic bytes "QLNK" identifying UnityDriver packets.
public let packetMagic: UInt32 = 0x514C4E4B

/// Current wire protocol version.
public let protocolVersion: UInt16 = 1

/// 16-byte packet header preceding every payload on the wire.
public struct QuestPacketHeader: Sendable {
    public let magic: UInt32
    public let version: UInt16
    public let type: PacketType
    public let payloadLength: UInt32
    public let sequenceNumber: UInt32

    public static let size = 16

    public init(type: PacketType, payloadLength: UInt32, sequenceNumber: UInt32) {
        self.magic = packetMagic
        self.version = protocolVersion
        self.type = type
        self.payloadLength = payloadLength
        self.sequenceNumber = sequenceNumber
    }
}

// MARK: - Packet Types

public enum PacketType: UInt16, Sendable {
    // Control channel
    case handshake       = 0x0001
    case handshakeAck    = 0x0002
    case config          = 0x0003
    case configAck       = 0x0004
    case keepAlive       = 0x0005
    case disconnect      = 0x0006

    // Video channel
    case videoConfig     = 0x0100
    case videoFrame      = 0x0101
    case videoIDRRequest = 0x0102

    // Tracking channel
    case headPose        = 0x0200
    case controllerState = 0x0201
    case handTracking    = 0x0202
    case boundaryData    = 0x0203

    // Audio channel
    case audioData       = 0x0300
    case micData         = 0x0301

    // Timing
    case timeSync        = 0x0400
    case timeSyncReply   = 0x0401
    case frameStats      = 0x0402
}

// MARK: - Transport Channel

public enum TransportChannel: UInt8, Sendable {
    case control  = 0
    case video    = 1
    case tracking = 2
    case audio    = 3
    case stats    = 4
}

public enum PacketPriority: Sendable {
    case realtime
    case high
    case normal
    case low
}

// MARK: - Header Serialization

extension QuestPacketHeader {
    public func serialize() -> Data {
        var data = Data(capacity: Self.size)
        withUnsafeBytes(of: magic.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: version.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: type.rawValue.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: payloadLength.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: sequenceNumber.littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    public static func deserialize(from data: Data) -> QuestPacketHeader? {
        guard data.count >= size else { return nil }
        return data.withUnsafeBytes { buf in
            let magic = buf.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
            guard magic == packetMagic else { return nil }

            let version = buf.loadUnaligned(fromByteOffset: 4, as: UInt16.self).littleEndian
            let typeRaw = buf.loadUnaligned(fromByteOffset: 6, as: UInt16.self).littleEndian
            let payloadLength = buf.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
            let sequenceNumber = buf.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian

            guard let type = PacketType(rawValue: typeRaw) else { return nil }
            _ = version // reserved for future version negotiation

            return QuestPacketHeader(
                type: type,
                payloadLength: payloadLength,
                sequenceNumber: sequenceNumber
            )
        }
    }
}

// MARK: - Control Packets

public struct HandshakePacket: Sendable {
    public let protocolVersion: UInt16
    public let clientName: String
    public let capabilities: UInt32

    public init(protocolVersion: UInt16 = QuestTransport.protocolVersion,
                clientName: String = "UnityDriver-macOS",
                capabilities: UInt32 = 0xFFFF) {
        self.protocolVersion = protocolVersion
        self.clientName = clientName
        self.capabilities = capabilities
    }

    public func serialize() -> Data {
        var data = Data()
        withUnsafeBytes(of: protocolVersion.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: capabilities.littleEndian) { data.append(contentsOf: $0) }
        let nameData = clientName.data(using: .utf8) ?? Data()
        withUnsafeBytes(of: UInt16(nameData.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(nameData)
        return data
    }
}

public struct ConfigPacket: Sendable {
    public let width: UInt32
    public let height: UInt32
    public let refreshRate: UInt32
    public let codec: UInt8          // 0 = H.264, 1 = HEVC
    public let bitrateKbps: UInt32

    public init(width: UInt32, height: UInt32, refreshRate: UInt32,
                codec: UInt8 = 0, bitrateKbps: UInt32 = 150_000) {
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.codec = codec
        self.bitrateKbps = bitrateKbps
    }

    public static let serializedSize = 17

    public func serialize() -> Data {
        var data = Data(capacity: Self.serializedSize)
        withUnsafeBytes(of: width.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: height.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: refreshRate.littleEndian) { data.append(contentsOf: $0) }
        data.append(codec)
        withUnsafeBytes(of: bitrateKbps.littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    public static func deserialize(from data: Data) -> ConfigPacket? {
        guard data.count >= serializedSize else { return nil }
        return data.withUnsafeBytes { buf in
            ConfigPacket(
                width: buf.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian,
                height: buf.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian,
                refreshRate: buf.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian,
                codec: buf.loadUnaligned(fromByteOffset: 12, as: UInt8.self),
                bitrateKbps: buf.loadUnaligned(fromByteOffset: 13, as: UInt32.self).littleEndian
            )
        }
    }
}

// MARK: - Video Packets

public struct VideoFramePacket: Sendable {
    public let sequenceNumber: UInt32
    public let frameIndex: UInt64
    public let poseTimestamp: UInt64
    public let encodedTimestamp: UInt64
    public let isIDR: Bool
    public let totalFragments: UInt16
    public let fragmentIndex: UInt16
    public let payload: Data

    public init(sequenceNumber: UInt32, frameIndex: UInt64, poseTimestamp: UInt64,
                encodedTimestamp: UInt64, isIDR: Bool, totalFragments: UInt16,
                fragmentIndex: UInt16, payload: Data) {
        self.sequenceNumber = sequenceNumber
        self.frameIndex = frameIndex
        self.poseTimestamp = poseTimestamp
        self.encodedTimestamp = encodedTimestamp
        self.isIDR = isIDR
        self.totalFragments = totalFragments
        self.fragmentIndex = fragmentIndex
        self.payload = payload
    }

    /// Header size before payload: 4 + 8 + 8 + 8 + 1 + 2 + 2 = 33 bytes
    public static let headerSize = 33

    public func serialize() -> Data {
        var data = Data(capacity: Self.headerSize + payload.count)
        withUnsafeBytes(of: sequenceNumber.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: frameIndex.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: poseTimestamp.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: encodedTimestamp.littleEndian) { data.append(contentsOf: $0) }
        data.append(isIDR ? 1 : 0)
        withUnsafeBytes(of: totalFragments.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: fragmentIndex.littleEndian) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }
}

// MARK: - Frame Acknowledgment

/// Sent by Quest after rendering a decoded frame.
/// Carries credit-based flow control: the Mac should only send
/// as many frames as `availableCredits` allows.
public struct FrameAckPacket: Sendable {
    public let lastRenderedFrame: UInt64
    public let availableCredits: UInt8

    public static let serializedSize = 9

    public init(lastRenderedFrame: UInt64, availableCredits: UInt8) {
        self.lastRenderedFrame = lastRenderedFrame
        self.availableCredits = availableCredits
    }

    public func serialize() -> Data {
        var data = Data(capacity: Self.serializedSize)
        withUnsafeBytes(of: lastRenderedFrame.littleEndian) { data.append(contentsOf: $0) }
        data.append(availableCredits)
        return data
    }

    public static func deserialize(from data: Data) -> FrameAckPacket? {
        guard data.count >= serializedSize else { return nil }
        return data.withUnsafeBytes { buf in
            FrameAckPacket(
                lastRenderedFrame: buf.loadUnaligned(fromByteOffset: 0, as: UInt64.self).littleEndian,
                availableCredits: buf.loadUnaligned(fromByteOffset: 8, as: UInt8.self)
            )
        }
    }
}

// MARK: - Time Sync

public struct TimeSyncPacket: Sendable {
    public let t1: UInt64  // Mac send time
    public let t2: UInt64  // Quest receive time
    public let t3: UInt64  // Quest send time
    public let t4: UInt64  // Mac receive time

    public static let serializedSize = 32

    public init(t1: UInt64, t2: UInt64 = 0, t3: UInt64 = 0, t4: UInt64 = 0) {
        self.t1 = t1
        self.t2 = t2
        self.t3 = t3
        self.t4 = t4
    }

    public func serialize() -> Data {
        var data = Data(capacity: Self.serializedSize)
        withUnsafeBytes(of: t1.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: t2.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: t3.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: t4.littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    public static func deserialize(from data: Data) -> TimeSyncPacket? {
        guard data.count >= serializedSize else { return nil }
        return data.withUnsafeBytes { buf in
            TimeSyncPacket(
                t1: buf.loadUnaligned(fromByteOffset: 0, as: UInt64.self).littleEndian,
                t2: buf.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian,
                t3: buf.loadUnaligned(fromByteOffset: 16, as: UInt64.self).littleEndian,
                t4: buf.loadUnaligned(fromByteOffset: 24, as: UInt64.self).littleEndian
            )
        }
    }
}
