import Foundation
import Network
import os

/// TCP server transport for QLNK protocol over ADB reverse port forwarding.
///
/// Setup: run `adb reverse tcp:9944 tcp:9944` to bridge Quest→Mac.
/// The Quest companion app connects to its own localhost:9944,
/// which ADB tunnels to the Mac's localhost:9944 where this server listens.
public final class TCPServerTransport: @unchecked Sendable, TransportProtocol {
    private let logger = Logger(subsystem: "com.unitydriver", category: "tcp-server")

    private let port: UInt16
    private var listener: NWListener?
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "tcp-server", qos: .userInteractive)

    // Channel routing: parse QLNK headers to determine channel
    private var channelContinuations: [TransportChannel: AsyncStream<Data>.Continuation] = [:]
    private let continuationLock = NSLock()

    // Read buffer for TCP stream reassembly
    private var readBuffer = Data()
    private let bufferLock = NSLock()

    public private(set) var connectionState: ConnectionState = .disconnected
    public var currentBandwidth: UInt64 { 100_000_000 } // 100 MB/s for USB
    public var roundTripTime: TimeInterval { 0.002 }     // ~2ms over USB

    public init(port: UInt16 = 9944) {
        self.port = port
    }

    /// Start listening for incoming TCP connections.
    public func connect() async throws {
        connectionState = .discovering
        logger.info("Starting TCP server on port \(self.port)...")

        return try await withCheckedThrowingContinuation { continuation in
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: .ipv4(.loopback),
                    port: NWEndpoint.Port(rawValue: port)!
                )

                let nwListener = try NWListener(using: params)

                nwListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.logger.info("TCP server listening on port \(self.port)")
                    case .failed(let error):
                        self.logger.error("Listener failed: \(error.localizedDescription)")
                        self.connectionState = .error(error.localizedDescription)
                        continuation.resume(throwing: TransportError.wifiConnectionFailed)
                    default:
                        break
                    }
                }

                nwListener.newConnectionHandler = { [weak self] newConn in
                    guard let self else { return }
                    self.logger.info("Quest connected via TCP")
                    self.connection = newConn

                    newConn.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            self.connectionState = .connecting
                            self.logger.info("TCP connection established")
                            // Stop accepting more connections
                            self.listener?.cancel()
                            // Start reading
                            self.startReceiving(newConn)
                            continuation.resume()
                        case .failed(let error):
                            self.logger.error("Connection failed: \(error.localizedDescription)")
                            self.connectionState = .error(error.localizedDescription)
                        case .cancelled:
                            self.connectionState = .disconnected
                        default:
                            break
                        }
                    }

                    newConn.start(queue: self.queue)
                }

                self.listener = nwListener
                nwListener.start(queue: queue)

            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    public func disconnect() async {
        connection?.cancel()
        listener?.cancel()
        connection = nil
        listener = nil
        connectionState = .disconnected

        continuationLock.lock()
        for (_, cont) in channelContinuations {
            cont.finish()
        }
        channelContinuations.removeAll()
        continuationLock.unlock()

        logger.info("TCP server stopped")
    }

    public func send(_ data: Data, channel: TransportChannel, priority: PacketPriority) async throws {
        guard let conn = connection else {
            throw TransportError.notConnected
        }

        return try await withCheckedThrowingContinuation { continuation in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// Send data directly on the NWConnection without async/await.
    /// Completion fires on a global queue (NOT the connection's queue)
    /// to avoid deadlocking when the caller blocks with a semaphore.
    private static let sendCompletionQueue = DispatchQueue(label: "tcp-send-completion", qos: .userInteractive)

    public func sendDirect(_ data: Data, completion: @escaping (Error?) -> Void) {
        guard let conn = connection else {
            completion(TransportError.notConnected)
            return
        }
        conn.send(content: data, completion: .contentProcessed { error in
            Self.sendCompletionQueue.async {
                completion(error)
            }
        })
    }

    public func receive(channel: TransportChannel) -> AsyncStream<Data> {
        AsyncStream { continuation in
            continuationLock.lock()
            channelContinuations[channel] = continuation
            continuationLock.unlock()

            continuation.onTermination = { [weak self] _ in
                self?.continuationLock.lock()
                self?.channelContinuations.removeValue(forKey: channel)
                self?.continuationLock.unlock()
            }
        }
    }

    // MARK: - TCP Stream Reading

    private func startReceiving(_ conn: NWConnection) {
        receiveNext(conn)
    }

    private func receiveNext(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let data = content, !data.isEmpty {
                self.bufferLock.lock()
                self.readBuffer.append(data)
                self.processBuffer()
                self.bufferLock.unlock()
            }

            if isComplete || error != nil {
                self.logger.info("TCP connection closed")
                self.connectionState = .disconnected
                return
            }

            // Continue reading
            self.receiveNext(conn)
        }
    }

    /// Parse complete QLNK packets from the TCP read buffer.
    /// Must be called while holding bufferLock.
    private func processBuffer() {
        while readBuffer.count >= QuestPacketHeader.size {
            guard let header = QuestPacketHeader.deserialize(from: readBuffer) else {
                // Invalid data — skip one byte and retry
                readBuffer.removeFirst()
                continue
            }

            let totalSize = QuestPacketHeader.size + Int(header.payloadLength)
            guard readBuffer.count >= totalSize else {
                // Incomplete packet — wait for more data
                return
            }

            // Extract the full packet (header + payload)
            let packetData = readBuffer.prefix(totalSize)
            readBuffer.removeFirst(totalSize)

            // Route to appropriate channel based on packet type
            let channel = channelForPacketType(header.type)

            continuationLock.lock()
            let cont = channelContinuations[channel]
            continuationLock.unlock()

            cont?.yield(Data(packetData))
        }
    }

    private func channelForPacketType(_ type: PacketType) -> TransportChannel {
        switch type {
        case .handshake, .handshakeAck, .config, .configAck, .keepAlive, .disconnect:
            return .control
        case .videoConfig, .videoFrame, .videoIDRRequest:
            return .video
        case .headPose, .controllerState, .handTracking, .boundaryData:
            return .tracking
        case .audioData, .micData:
            return .audio
        case .timeSync, .timeSyncReply, .frameStats:
            return .stats
        }
    }
}
