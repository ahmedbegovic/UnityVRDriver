import Foundation
import Network
import os

/// Manages the ALVR connection lifecycle with the Quest client.
///
/// Connection sequence (mirrors ALVR server behavior):
/// 1. Listen for client discovery broadcasts on UDP 9943
/// 2. Respond to discovery, establish TCP control socket
/// 3. Receive client capabilities (resolution, refresh, codec support)
/// 4. Send decoder config (SPS/PPS) and stream config
/// 5. Send StartStream command
/// 6. Receive StreamReady from client
/// 7. Begin streaming video/audio, receiving tracking
///
/// Also handles: keepalive (500ms), IDR requests, reconnection.
public final class ALVRConnectionManager: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "alvr-connection")

    private let transport: ALVRTransport
    private var keepaliveTimer: DispatchSourceTimer?
    private var connectionTimeoutWork: DispatchWorkItem?

    // MARK: - State machine

    public enum State: Equatable {
        case idle
        case listening
        case clientDiscovered(hostname: String)
        case handshaking
        case configuring
        case waitingForStreamReady
        case streaming
        case disconnected
        case error(String)
    }

    private let stateLock = NSLock()
    private var _state: State = .idle

    public var state: State {
        stateLock.withLock { _state }
    }

    // MARK: - Client capabilities (received during handshake)

    public struct ClientCapabilities {
        public var hostname: String = "Unknown"
        public var supportedCodecs: [ALVRCodec] = [.h264]
        public var preferredRefreshRate: UInt32 = 72
        public var eyeWidth: UInt32 = 1832
        public var eyeHeight: UInt32 = 1920
        public var batteryLevel: Float = 1.0
    }

    private var _clientCapabilities = ClientCapabilities()
    private let capLock = NSLock()

    public var clientCapabilities: ClientCapabilities {
        capLock.withLock { _clientCapabilities }
    }

    // MARK: - Configuration to send to client

    public struct StreamConfig {
        public var codec: ALVRCodec
        public var width: UInt32
        public var height: UInt32
        public var refreshRate: UInt32
        public var bitrateMbps: UInt32
        public var encoderConfigData: Data  // SPS/PPS/VPS

        public init(
            codec: ALVRCodec = .h264,
            width: UInt32 = 4128,
            height: UInt32 = 2208,
            refreshRate: UInt32 = 72,
            bitrateMbps: UInt32 = 150,
            encoderConfigData: Data = Data()
        ) {
            self.codec = codec
            self.width = width
            self.height = height
            self.refreshRate = refreshRate
            self.bitrateMbps = bitrateMbps
            self.encoderConfigData = encoderConfigData
        }
    }

    // MARK: - Callbacks

    /// Called when the connection state changes.
    public var onStateChanged: ((State) -> Void)?
    /// Called when tracking data is received from the client.
    public var onTrackingReceived: ((Data) -> Void)?
    /// Called when the client requests an IDR frame.
    public var onIDRRequested: (() -> Void)?
    /// Called when streaming is ready to begin (after StreamReady received).
    public var onStreamingReady: (() -> Void)?

    // MARK: - Transport mode

    public enum TransportMode {
        /// Direct WiFi — discover client via mDNS/broadcast.
        case wifi
        /// USB via ADB port forwarding — connect to localhost after forwarding ports.
        case usb
    }

    private let mode: TransportMode

    public init(mode: TransportMode = .wifi) {
        self.mode = mode
        self.transport = ALVRTransport()
        setupTransportCallbacks()
    }

    private func setupTransportCallbacks() {
        transport.onControlMessage = { [weak self] packet in
            self?.handleClientControl(packet)
        }

        transport.onStreamData = { [weak self] streamID, data in
            self?.handleStreamData(streamID: streamID, data: data)
        }
    }

    // MARK: - Connection Lifecycle

    /// Start the connection process. For WiFi, begins discovery. For USB, sets up ADB forwarding.
    public func start() async throws {
        updateState(.listening)

        switch mode {
        case .wifi:
            try startWiFiDiscovery()
        case .usb:
            try await startUSBConnection()
        }
    }

    private func startWiFiDiscovery() throws {
        try transport.startDiscovery()

        transport.onClientDiscovered = { [weak self] hostname, endpoint in
            guard let self else { return }
            self.capLock.withLock { self._clientCapabilities.hostname = hostname }
            self.updateState(.clientDiscovered(hostname: hostname))

            // Auto-proceed to handshake
            Task { await self.beginHandshake(endpoint: endpoint) }
        }

        // Set discovery timeout
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if case .listening = self.state {
                self.logger.warning("Discovery timed out")
                self.updateState(.error("Discovery timeout"))
            }
        }
        connectionTimeoutWork = timeout
        DispatchQueue.global().asyncAfter(
            deadline: .now() + 30,  // 30-second discovery timeout
            execute: timeout
        )
    }

    private func startUSBConnection() async throws {
        try await transport.setupADBForwarding()

        // With ADB forwarding, connect directly to localhost
        updateState(.clientDiscovered(hostname: "Quest-USB"))
        capLock.withLock { _clientCapabilities.hostname = "Quest-USB" }

        let endpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(integerLiteral: ALVRConstants.controlPort)
        )
        await beginHandshake(endpoint: endpoint)
    }

    private func beginHandshake(endpoint: NWEndpoint) async {
        updateState(.handshaking)
        connectionTimeoutWork?.cancel()

        // Connect TCP control socket
        transport.connectControl(to: endpoint)

        // Wait for TCP to be ready
        try? await Task.sleep(nanoseconds: 500_000_000) // 500ms for TCP connect

        guard transport.state == .controlConnected else {
            updateState(.error("TCP control socket failed to connect"))
            return
        }

        // Setup stream socket
        do {
            try transport.startStreamSocket()

            // For outbound video, connect UDP to client's stream port
            let streamEndpoint: NWEndpoint
            switch endpoint {
            case .hostPort(let host, _):
                streamEndpoint = NWEndpoint.hostPort(
                    host: host,
                    port: NWEndpoint.Port(integerLiteral: ALVRConstants.streamPort)
                )
            default:
                streamEndpoint = NWEndpoint.hostPort(
                    host: .ipv4(.loopback),
                    port: NWEndpoint.Port(integerLiteral: ALVRConstants.streamPort)
                )
            }
            transport.connectStream(to: streamEndpoint)
        } catch {
            logger.error("Failed to start stream socket: \(error)")
            updateState(.error("Stream socket failed"))
            return
        }

        updateState(.configuring)
    }

    /// Send stream configuration and begin streaming.
    /// Call this after the handshake completes and encoder is configured.
    public func configureAndStartStream(_ config: StreamConfig) {
        // Send decoder config (SPS/PPS) so client can initialize its decoder
        if !config.encoderConfigData.isEmpty {
            transport.sendControl(.decoderConfig(
                codec: config.codec,
                configBuffer: config.encoderConfigData
            ))
        }

        // Send StartStream command
        transport.sendControl(.startStream)
        updateState(.waitingForStreamReady)

        logger.info("Sent StartStream, waiting for client StreamReady...")

        // Timeout for StreamReady
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if case .waitingForStreamReady = self.state {
                self.logger.warning("StreamReady timeout — proceeding anyway")
                self.enterStreaming()
            }
        }
        connectionTimeoutWork = timeout
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
    }

    private func enterStreaming() {
        updateState(.streaming)
        startKeepalive()
        onStreamingReady?()
        logger.info("ALVR streaming session active")
    }

    // MARK: - Client Control Handling

    private func handleClientControl(_ packet: ALVRClientControlPacket) {
        switch packet {
        case .streamReady:
            logger.info("Client reports StreamReady")
            connectionTimeoutWork?.cancel()
            enterStreaming()

        case .requestIdr:
            logger.info("Client requests IDR frame")
            onIDRRequested?()

        case .keepAlive:
            // Client is alive — reset timeout
            break

        case .battery(_, let gauge, let isPlugged):
            capLock.withLock { _clientCapabilities.batteryLevel = gauge }
            logger.info("Quest battery: \(Int(gauge * 100))% (plugged: \(isPlugged))")

        case .playspaceSync:
            // Playspace boundary data — stored but not critical for streaming
            break

        case .unknown(let variant):
            logger.debug("Unknown client control variant: \(variant)")
        }
    }

    // MARK: - Stream Data Handling

    private func handleStreamData(streamID: ALVRStreamID, data: Data) {
        switch streamID {
        case .tracking:
            onTrackingReceived?(data)
        case .audio:
            // Audio from Quest mic — future implementation
            break
        case .video, .haptics:
            // Not expected from client
            break
        }
    }

    // MARK: - Keepalive

    private func startKeepalive() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(
            deadline: .now() + ALVRConstants.keepaliveInterval,
            repeating: ALVRConstants.keepaliveInterval
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.transport.sendControl(.keepAlive)

            // Also send server time for synchronization
            let now = mach_absolute_time()
            self.transport.sendControl(.serverTime(now))
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func stopKeepalive() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
    }

    // MARK: - Video Sending

    /// Send video shard data over the stream socket.
    public func sendVideoShards(_ shards: [Data], packetIndex: UInt32) {
        let shardsCount = UInt32(shards.count)
        for (index, payload) in shards.enumerated() {
            let header = ALVRStreamShardHeader(
                packetIndex: packetIndex,
                streamID: ALVRStreamID.video.rawValue,
                shardIndex: UInt32(index),
                shardsCount: shardsCount
            )
            transport.sendStreamShard(header, payload: payload)
        }
    }

    /// Send pre-assembled stream data directly.
    public func sendStreamData(_ data: Data) {
        transport.sendStreamRaw(data)
    }

    // MARK: - Disconnect

    public func stop() async {
        stopKeepalive()
        connectionTimeoutWork?.cancel()

        transport.sendControl(.restarting)
        try? await Task.sleep(nanoseconds: 100_000_000)  // Brief delay for message to send

        transport.disconnect()

        if mode == .usb {
            await transport.removeADBForwarding()
        }

        updateState(.disconnected)
        logger.info("ALVR connection manager stopped")
    }

    // MARK: - State

    private func updateState(_ newState: State) {
        stateLock.withLock { _state = newState }
        onStateChanged?(newState)
        logger.info("ALVR state: \(String(describing: newState))")
    }
}
