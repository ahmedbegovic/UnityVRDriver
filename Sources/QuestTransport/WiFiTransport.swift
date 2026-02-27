import Foundation
import Network
import os

/// Wi-Fi transport using QUIC protocol via Network.framework.
public final class WiFiTransport: @unchecked Sendable, TransportProtocol {
    private let logger = Logger(subsystem: "com.unitydriver", category: "wifi")

    /// Default port for Quest Link Wi-Fi communication.
    private static let defaultPort: UInt16 = 9944

    /// Bonjour service type for Quest discovery.
    private static let bonjourServiceType = "_questlink._udp"

    private var connection: NWConnection?
    private var listener: NWListener?
    private var browser: NWBrowser?

    // QUIC streams per channel
    private var videoStream: NWConnection?
    private var trackingStream: NWConnection?
    private var audioOutStream: NWConnection?
    private var audioInStream: NWConnection?
    private var controlStream: NWConnection?

    private var _connectionState: ConnectionState = .disconnected
    private let stateLock = NSLock()

    private var channelContinuations: [TransportChannel: AsyncStream<Data>.Continuation] = [:]
    private let continuationLock = NSLock()

    public var connectionState: ConnectionState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _connectionState
    }

    public var currentBandwidth: UInt64 { 0 }
    public var roundTripTime: TimeInterval { 0 }

    public init() {}

    // MARK: - Connection

    public func connect() async throws {
        updateState(.discovering)

        // Discover Quest on local network via Bonjour
        let endpoint = try await discoverQuest()

        updateState(.connecting)

        // Create QUIC connection
        let quicOptions = NWProtocolQUIC.Options(alpn: ["questlink-v1"])
        quicOptions.idleTimeout = 30_000

        let params = NWParameters(quic: quicOptions)
        params.serviceClass = .interactiveVideo
        params.requiredInterfaceType = .wifi

        connection = NWConnection(to: endpoint, using: params)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection?.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.updateState(.configuring)
                    self?.logger.info("QUIC connection established")
                    continuation.resume()
                case .failed(let error):
                    self?.updateState(.error(error.localizedDescription))
                    continuation.resume(throwing: TransportError.wifiConnectionFailed)
                case .cancelled:
                    self?.updateState(.disconnected)
                default:
                    break
                }
            }
            connection?.start(queue: .global(qos: .userInteractive))
        }

        // Start receiving data
        startReceiveLoop()
        updateState(.streaming)
    }

    public func disconnect() async {
        connection?.cancel()
        videoStream?.cancel()
        trackingStream?.cancel()
        audioOutStream?.cancel()
        audioInStream?.cancel()
        controlStream?.cancel()
        browser?.cancel()

        continuationLock.withLock {
            for (_, cont) in channelContinuations {
                cont.finish()
            }
            channelContinuations.removeAll()
        }

        updateState(.disconnected)
        logger.info("Wi-Fi transport disconnected")
    }

    // MARK: - Send/Receive

    public func send(_ data: Data, channel: TransportChannel, priority: PacketPriority) async throws {
        guard let conn = connection else {
            throw TransportError.notConnected
        }

        switch channel {
        case .tracking:
            // QUIC datagrams for tracking — unreliable but lowest latency
            conn.send(
                content: data,
                contentContext: .init(identifier: "tracking"),
                isComplete: true,
                completion: .idempotent
            )

        case .video:
            conn.send(
                content: data,
                contentContext: .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        self.logger.warning("Video send error: \(error)")
                    }
                }
            )

        case .audio:
            conn.send(
                content: data,
                contentContext: .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { _ in }
            )

        case .control, .stats:
            conn.send(
                content: data,
                contentContext: .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { _ in }
            )
        }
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

    // MARK: - Private

    private func updateState(_ state: ConnectionState) {
        stateLock.lock()
        _connectionState = state
        stateLock.unlock()
    }

    private func discoverQuest() async throws -> NWEndpoint {
        try await withCheckedThrowingContinuation { continuation in
            let params = NWParameters()
            params.includePeerToPeer = true

            let descriptor = NWBrowser.Descriptor.bonjour(
                type: Self.bonjourServiceType,
                domain: nil
            )

            browser = NWBrowser(for: descriptor, using: params)

            browser?.browseResultsChangedHandler = { [weak self] results, _ in
                guard let result = results.first else { return }
                self?.browser?.cancel()
                continuation.resume(returning: result.endpoint)
            }

            browser?.stateUpdateHandler = { state in
                if case .failed(let error) = state {
                    continuation.resume(throwing: error)
                }
            }

            browser?.start(queue: .global(qos: .userInteractive))

            // Timeout after 10 seconds
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
                if self?.connectionState == .discovering {
                    self?.browser?.cancel()
                    continuation.resume(throwing: TransportError.wifiConnectionFailed)
                }
            }
        }
    }

    private func startReceiveLoop() {
        receiveNext()
    }

    private func receiveNext() {
        connection?.receive(minimumIncompleteLength: QuestPacketHeader.size,
                           maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self, let data = content else {
                if let error {
                    self?.logger.warning("Receive error: \(error)")
                }
                return
            }

            self.dispatchReceivedData(data)

            if !isComplete {
                self.receiveNext()
            }
        }
    }

    private func dispatchReceivedData(_ data: Data) {
        guard let header = QuestPacketHeader.deserialize(from: data) else { return }

        let channel: TransportChannel
        switch header.type {
        case .handshake, .handshakeAck, .config, .configAck, .keepAlive, .disconnect:
            channel = .control
        case .videoConfig, .videoFrame, .videoIDRRequest:
            channel = .video
        case .headPose, .controllerState, .handTracking, .boundaryData:
            channel = .tracking
        case .audioData, .micData:
            channel = .audio
        case .timeSync, .timeSyncReply, .frameStats:
            channel = .stats
        }

        continuationLock.lock()
        let continuation = channelContinuations[channel]
        continuationLock.unlock()

        continuation?.yield(data)
    }
}
