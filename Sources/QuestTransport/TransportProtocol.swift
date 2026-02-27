import Foundation

// MARK: - Connection State

public enum ConnectionState: Sendable, Equatable {
    case disconnected
    case discovering
    case connecting
    case configuring
    case streaming
    case error(String)

    public static func == (lhs: ConnectionState, rhs: ConnectionState) -> Bool {
        switch (lhs, rhs) {
        case (.disconnected, .disconnected),
             (.discovering, .discovering),
             (.connecting, .connecting),
             (.configuring, .configuring),
             (.streaming, .streaming):
            return true
        case (.error(let a), .error(let b)):
            return a == b
        default:
            return false
        }
    }
}

// MARK: - Transport Protocol

/// Unified interface for both USB and Wi-Fi transports.
public protocol TransportProtocol: AnyObject, Sendable {
    var connectionState: ConnectionState { get }

    func connect() async throws
    func disconnect() async

    /// Send data on a specific channel with priority.
    func send(_ data: Data, channel: TransportChannel, priority: PacketPriority) async throws

    /// Receive a continuous stream of packets from a specific channel.
    func receive(channel: TransportChannel) -> AsyncStream<Data>

    /// Current estimated bandwidth in bytes/sec.
    var currentBandwidth: UInt64 { get }

    /// Current estimated round-trip time.
    var roundTripTime: TimeInterval { get }
}

// MARK: - Inbound/Outbound Packet

public struct InboundPacket: Sendable {
    public let header: QuestPacketHeader
    public let payload: Data

    public init(header: QuestPacketHeader, payload: Data) {
        self.header = header
        self.payload = payload
    }
}

public struct OutboundPacket: Sendable {
    public let channel: TransportChannel
    public let priority: PacketPriority
    public let data: Data

    public init(channel: TransportChannel, priority: PacketPriority, data: Data) {
        self.channel = channel
        self.priority = priority
        self.data = data
    }
}
