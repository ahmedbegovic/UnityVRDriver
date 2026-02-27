import Foundation
import Network
import os

/// ALVR-compatible transport using TCP (control) + UDP (streaming).
/// Supports both WiFi (direct connection) and USB (via ADB port forwarding to localhost).
public final class ALVRTransport: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "alvr-transport")

    // MARK: - Network connections

    /// TCP control connection to the Quest client.
    private var controlConnection: NWConnection?
    /// UDP listener for stream data from Quest.
    private var streamListener: NWListener?
    /// UDP connection for sending stream data to Quest.
    private var streamConnection: NWConnection?

    /// UDP listener for client discovery broadcasts.
    private var discoveryListener: NWListener?

    // MARK: - State

    private let stateLock = NSLock()
    private var _state: ALVRTransportState = .idle
    private var clientEndpoint: NWEndpoint?
    private var clientHostname: String?
    private var clientProtocolID: UInt64 = 0
    private var frameAccumulator = ALVRFrameAccumulator()

    // MARK: - Callbacks

    /// Called when a client is discovered via UDP broadcast.
    public var onClientDiscovered: ((String, NWEndpoint) -> Void)?
    /// Called when a control message is received from the client.
    public var onControlMessage: ((ALVRClientControlPacket) -> Void)?
    /// Called when stream data (tracking/audio) is received.
    public var onStreamData: ((ALVRStreamID, Data) -> Void)?
    /// Called on state change.
    public var onStateChanged: ((ALVRTransportState) -> Void)?

    // MARK: - Shard reassembly

    private struct PendingPacket {
        let shardsCount: UInt32
        var receivedShards: [UInt32: Data]
    }
    private var pendingPackets: [UInt32: PendingPacket] = [:]
    private let reassemblyLock = NSLock()

    public var state: ALVRTransportState {
        stateLock.withLock { _state }
    }

    public init() {}

    // MARK: - Discovery

    /// Start listening for ALVR client discovery broadcasts on UDP port 9943.
    public func startDiscovery() throws {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.any),
            port: NWEndpoint.Port(integerLiteral: ALVRConstants.controlPort)
        )

        let listener = try NWListener(using: params)
        self.discoveryListener = listener

        listener.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.logger.info("Discovery listener ready on port \(ALVRConstants.controlPort)")
            case .failed(let error):
                self.logger.error("Discovery listener failed: \(error)")
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleDiscoveryConnection(connection)
        }

        listener.start(queue: .global(qos: .userInitiated))
        updateState(.listening)
        logger.info("Started ALVR discovery listener")
    }

    /// Stop listening for discovery broadcasts.
    public func stopDiscovery() {
        discoveryListener?.cancel()
        discoveryListener = nil
    }

    private func handleDiscoveryConnection(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))

        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, let data = content else {
                connection.cancel()
                return
            }

            if let discovery = ALVRDiscoveryPacket.deserialize(from: data) {
                self.logger.info("Discovered ALVR client: \(discovery.hostname)")
                self.clientProtocolID = discovery.protocolID
                self.clientHostname = discovery.hostname
                self.clientEndpoint = connection.endpoint

                // Send discovery response with matching protocol ID
                let response = ALVRDiscoveryPacket.serverResponse(
                    protocolID: discovery.protocolID,
                    hostname: "UnityDriver-Mac"
                )
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.cancel()
                })

                self.updateState(.clientDiscovered)
                self.onClientDiscovered?(discovery.hostname, connection.endpoint)
            } else {
                connection.cancel()
            }
        }
    }

    // MARK: - Control Socket (TCP)

    /// Connect the TCP control socket to the discovered client.
    public func connectControl(to endpoint: NWEndpoint) {
        let params = NWParameters.tcp
        params.serviceClass = .interactiveVideo

        let connection = NWConnection(to: endpoint, using: params)
        self.controlConnection = connection

        connection.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.logger.info("TCP control socket connected")
                self.updateState(.controlConnected)
                self.startControlReceive()
            case .failed(let error):
                self.logger.error("TCP control failed: \(error)")
                self.updateState(.error("TCP control failed: \(error)"))
            case .waiting(let error):
                self.logger.warning("TCP control waiting: \(error)")
            default:
                break
            }
        }

        connection.start(queue: .global(qos: .userInitiated))
    }

    /// Connect TCP control to a specific host and port (for ADB-forwarded USB).
    public func connectControl(host: String, port: UInt16) {
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(integerLiteral: port)
        )
        connectControl(to: endpoint)
    }

    /// Send a control message to the client over TCP.
    public func sendControl(_ packet: ALVRServerControlPacket) {
        guard let connection = controlConnection else {
            logger.warning("Cannot send control: no TCP connection")
            return
        }

        let payload = packet.serialize()
        let framed = ALVRFraming.frame(payload)

        connection.send(content: framed, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.logger.error("Control send failed: \(error)")
            }
        })
    }

    private func startControlReceive() {
        controlConnection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let data = content {
                let frames = self.frameAccumulator.append(data)
                for frame in frames {
                    self.handleControlFrame(frame)
                }
            }

            if isComplete {
                self.logger.info("TCP control connection closed by client")
                self.updateState(.disconnected)
                return
            }

            if let error {
                self.logger.error("Control receive error: \(error)")
                return
            }

            // Continue receiving
            self.startControlReceive()
        }
    }

    private func handleControlFrame(_ data: Data) {
        do {
            let packet = try ALVRClientControlPacket.deserialize(from: data)
            logger.debug("Received client control: \(String(describing: packet))")
            onControlMessage?(packet)
        } catch {
            logger.warning("Failed to deserialize client control: \(error)")
        }
    }

    // MARK: - Stream Socket (UDP)

    /// Start the UDP stream socket for video/tracking/audio data.
    public func startStreamSocket() throws {
        // Create a UDP listener on the stream port
        let params = NWParameters.udp
        params.serviceClass = .interactiveVideo
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.any),
            port: NWEndpoint.Port(integerLiteral: ALVRConstants.streamPort)
        )

        let listener = try NWListener(using: params)
        self.streamListener = listener

        listener.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.logger.info("Stream socket ready on port \(ALVRConstants.streamPort)")
            case .failed(let error):
                self.logger.error("Stream socket failed: \(error)")
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleStreamConnection(connection)
        }

        listener.start(queue: .global(qos: .userInteractive))
    }

    /// Create an outbound UDP connection for sending stream data to client.
    public func connectStream(to endpoint: NWEndpoint) {
        let params = NWParameters.udp
        params.serviceClass = .interactiveVideo

        let connection = NWConnection(to: endpoint, using: params)
        self.streamConnection = connection

        connection.stateUpdateHandler = { [weak self] newState in
            if case .ready = newState {
                self?.logger.info("Outbound stream socket connected")
            }
        }

        connection.start(queue: .global(qos: .userInteractive))
    }

    /// Connect stream to a specific host and port.
    public func connectStream(host: String, port: UInt16) {
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(integerLiteral: port)
        )
        connectStream(to: endpoint)
    }

    /// Send a video shard over UDP.
    public func sendStreamShard(_ header: ALVRStreamShardHeader, payload: Data) {
        guard let connection = streamConnection else { return }

        var packet = header.serialize()
        packet.append(payload)

        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.logger.error("Stream send failed: \(error)")
            }
        })
    }

    /// Send raw data on the stream socket (for pre-built shard packets).
    public func sendStreamRaw(_ data: Data) {
        guard let connection = streamConnection else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func handleStreamConnection(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInteractive))
        receiveStreamData(on: connection)
    }

    private func receiveStreamData(on connection: NWConnection) {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, let data = content else { return }

            self.handleStreamPacket(data)

            // Continue receiving
            self.receiveStreamData(on: connection)
        }
    }

    private func handleStreamPacket(_ data: Data) {
        guard data.count > ALVRStreamShardHeader.size else { return }

        do {
            let header = try ALVRStreamShardHeader.deserialize(from: data)
            let payload = data.suffix(from: data.startIndex + ALVRStreamShardHeader.size)

            // Single-shard packets can be delivered immediately
            if header.shardsCount == 1 {
                if let streamID = ALVRStreamID(rawValue: header.streamID) {
                    onStreamData?(streamID, Data(payload))
                }
                return
            }

            // Multi-shard packets need reassembly
            reassemblyLock.withLock {
                var pending = pendingPackets[header.packetIndex] ??
                    PendingPacket(shardsCount: header.shardsCount, receivedShards: [:])
                pending.receivedShards[header.shardIndex] = Data(payload)

                if pending.receivedShards.count == Int(pending.shardsCount) {
                    // All shards received — reassemble
                    var assembled = Data()
                    for i in 0..<pending.shardsCount {
                        if let shard = pending.receivedShards[i] {
                            assembled.append(shard)
                        }
                    }
                    pendingPackets.removeValue(forKey: header.packetIndex)

                    if let streamID = ALVRStreamID(rawValue: header.streamID) {
                        onStreamData?(streamID, assembled)
                    }
                } else {
                    pendingPackets[header.packetIndex] = pending
                }
            }
        } catch {
            logger.warning("Failed to parse stream shard: \(error)")
        }
    }

    // MARK: - ADB Port Forwarding (USB mode)

    /// Set up ADB port forwarding for USB connection.
    /// Runs `adb forward tcp:PORT tcp:PORT` for both control and stream ports.
    public func setupADBForwarding() async throws {
        logger.info("Setting up ADB port forwarding...")

        try await runADB("forward", "tcp:\(ALVRConstants.controlPort)", "tcp:\(ALVRConstants.controlPort)")
        try await runADB("forward", "tcp:\(ALVRConstants.streamPort)", "tcp:\(ALVRConstants.streamPort)")

        logger.info("ADB port forwarding established")
    }

    /// Remove ADB port forwarding.
    public func removeADBForwarding() async {
        try? await runADB("forward", "--remove", "tcp:\(ALVRConstants.controlPort)")
        try? await runADB("forward", "--remove", "tcp:\(ALVRConstants.streamPort)")
    }

    private func runADB(_ args: String...) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["adb"] + args

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw TransportError.adbForwardingFailed(output)
        }
    }

    // MARK: - Disconnect

    public func disconnect() {
        discoveryListener?.cancel()
        discoveryListener = nil

        controlConnection?.cancel()
        controlConnection = nil

        streamListener?.cancel()
        streamListener = nil

        streamConnection?.cancel()
        streamConnection = nil

        reassemblyLock.withLock {
            pendingPackets.removeAll()
        }

        frameAccumulator = ALVRFrameAccumulator()
        updateState(.disconnected)
        logger.info("ALVR transport disconnected")
    }

    // MARK: - State

    private func updateState(_ newState: ALVRTransportState) {
        stateLock.withLock { _state = newState }
        onStateChanged?(newState)
    }
}

// MARK: - Transport State

public enum ALVRTransportState: Equatable {
    case idle
    case listening
    case clientDiscovered
    case controlConnected
    case streamReady
    case streaming
    case disconnected
    case error(String)
}
