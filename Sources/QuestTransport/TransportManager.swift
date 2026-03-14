import Foundation
import os

/// Manages transport lifecycle: discovery, connection, and mode switching.
public final class TransportManager: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "transport")
    private var activeTransport: (any TransportProtocol)?
    private var sequenceNumber: UInt32 = 0
    private let lock = NSLock()

    // Receive continuations keyed by channel
    private var channelStreams: [TransportChannel: AsyncStream<Data>.Continuation] = [:]

    public var connectionState: ConnectionState {
        activeTransport?.connectionState ?? .disconnected
    }

    public init() {}

    /// Start a TCP server and wait for a Quest to connect via ADB reverse port forwarding.
    /// Usage: run `adb reverse tcp:9944 tcp:9944` then launch the Quest companion app.
    public func listenForConnection(port: UInt16 = 9944) async throws {
        ensureADBReverse(port: port)
        logger.info("Starting TCP server on port \(port), waiting for Quest connection...")
        let tcp = TCPServerTransport(port: port)
        try await tcp.connect()
        activeTransport = tcp
        logger.info("Quest connected via TCP (ADB forwarding)")
    }

    /// Discover and connect to a Quest device. Tries USB first, then Wi-Fi.
    public func discover() async throws {
        logger.info("Starting Quest device discovery...")

        // Try USB first
        let usb = USBTransport()
        do {
            try await usb.connect()
            activeTransport = usb
            logger.info("Connected via USB")
            return
        } catch {
            logger.info("USB not available: \(error.localizedDescription). Trying Wi-Fi...")
        }

        // Fall back to Wi-Fi
        let wifi = WiFiTransport()
        try await wifi.connect()
        activeTransport = wifi
        logger.info("Connected via Wi-Fi")
    }

    /// Send a packet with header framing.
    public func sendPacket(type: PacketType, payload: Data,
                           channel: TransportChannel = .control,
                           priority: PacketPriority = .normal) async throws {
        guard let transport = activeTransport else {
            throw TransportError.notConnected
        }

        let seq = lock.withLock {
            let s = sequenceNumber
            sequenceNumber &+= 1
            return s
        }

        let header = QuestPacketHeader(
            type: type,
            payloadLength: UInt32(payload.count),
            sequenceNumber: seq
        )

        var packet = header.serialize()
        packet.append(payload)

        try await transport.send(packet, channel: channel, priority: priority)
    }

    /// Negotiate session configuration with the Quest.
    public func negotiate(config: ConfigPacket) async throws -> ConfigPacket {
        try await sendPacket(type: .config, payload: config.serialize())

        // Wait for ConfigAck from Quest
        let configStream = receiveChannel(.control)
        for await data in configStream {
            guard let header = QuestPacketHeader.deserialize(from: data) else { continue }
            if header.type == .configAck {
                let payloadStart = QuestPacketHeader.size
                let payload = data.subdata(in: payloadStart..<data.count)
                // Accept empty ack (Quest companion app sends header-only ack)
                if let ack = ConfigPacket.deserialize(from: payload) {
                    return ack
                }
                // Empty payload = Quest accepted our config as-is
                return config
            }
        }

        throw TransportError.negotiationFailed
    }

    /// Get a receive stream for a specific channel.
    public func receiveChannel(_ channel: TransportChannel) -> AsyncStream<Data> {
        guard let transport = activeTransport else {
            return AsyncStream { $0.finish() }
        }
        return transport.receive(channel: channel)
    }

    /// Perform handshake with Quest.
    public func performHandshake() async throws {
        let handshake = HandshakePacket()
        try await sendPacket(type: .handshake, payload: handshake.serialize())
        logger.info("Handshake sent, waiting for ack...")

        let controlStream = receiveChannel(.control)
        for await data in controlStream {
            guard let header = QuestPacketHeader.deserialize(from: data) else { continue }
            if header.type == .handshakeAck {
                logger.info("Handshake acknowledged")
                return
            }
        }
        throw TransportError.handshakeFailed
    }

    /// Send a framed packet without async/await. Uses DispatchSemaphore for blocking.
    /// Safe to call from any thread EXCEPT the NWConnection's dispatch queue.
    public func sendPacketSync(type: PacketType, payload: Data,
                               channel: TransportChannel = .control,
                               priority: PacketPriority = .normal) -> Bool {
        guard let transport = activeTransport else { return false }

        let seq = lock.withLock {
            let s = sequenceNumber
            sequenceNumber &+= 1
            return s
        }

        let header = QuestPacketHeader(
            type: type,
            payloadLength: UInt32(payload.count),
            sequenceNumber: seq
        )

        var packet = header.serialize()
        packet.append(payload)

        let sem = DispatchSemaphore(value: 0)
        var success = true

        // NWConnection.send is thread-safe
        if let tcp = transport as? TCPServerTransport {
            tcp.sendDirect(packet) { error in
                if error != nil { success = false }
                sem.signal()
            }
            sem.wait()
        } else {
            // Fallback for other transports
            success = false
        }

        return success
    }

    public func disconnect() async {
        await activeTransport?.disconnect()
        activeTransport = nil
    }

    private func ensureADBReverse(port: UInt16) {
        guard let adbPath = resolveADBExecutablePath() else {
            logger.warning("ADB reverse setup skipped on tcp:\(port): adb executable not found")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: adbPath)
        process.arguments = ["reverse", "tcp:\(port)", "tcp:\(port)"]

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                logger.info("ADB reverse ensured on tcp:\(port) via \(adbPath, privacy: .public)")
            } else {
                let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let errorText = String(data: errorData, encoding: .utf8) ?? "unknown error"
                logger.warning("ADB reverse setup failed on tcp:\(port): \(errorText, privacy: .public)")
            }
        } catch {
            logger.warning("Unable to launch adb reverse for tcp:\(port): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func resolveADBExecutablePath() -> String? {
        let env = ProcessInfo.processInfo.environment
        var candidates: [String] = []

        if let explicit = env["ADB_EXECUTABLE"], !explicit.isEmpty {
            candidates.append(explicit)
        }
        if let sdkRoot = env["ANDROID_SDK_ROOT"], !sdkRoot.isEmpty {
            candidates.append((sdkRoot as NSString).appendingPathComponent("platform-tools/adb"))
        }
        if let androidHome = env["ANDROID_HOME"], !androidHome.isEmpty {
            candidates.append((androidHome as NSString).appendingPathComponent("platform-tools/adb"))
        }

        candidates.append((NSHomeDirectory() as NSString).appendingPathComponent("Library/Android/sdk/platform-tools/adb"))
        candidates.append("/opt/homebrew/bin/adb")
        candidates.append("/usr/local/bin/adb")

        if let path = env["PATH"], !path.isEmpty {
            for directory in path.split(separator: ":") where !directory.isEmpty {
                candidates.append((String(directory) as NSString).appendingPathComponent("adb"))
            }
        }

        let fileManager = FileManager.default
        for candidate in candidates where fileManager.isExecutableFile(atPath: candidate) {
            return candidate
        }

        return nil
    }
}

// MARK: - Errors

public enum TransportError: Error, LocalizedError {
    case notConnected
    case handshakeFailed
    case negotiationFailed
    case usbDeviceNotFound
    case usbOpenFailed
    case usbTransferFailed(Int32)
    case wifiConnectionFailed
    case adbForwardingFailed(String)
    case discoveryTimeout
    case streamNotReady

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "No transport connected"
        case .handshakeFailed: return "Handshake with Quest failed"
        case .negotiationFailed: return "Configuration negotiation failed"
        case .usbDeviceNotFound: return "Quest USB device not found"
        case .usbOpenFailed: return "Failed to open USB device"
        case .usbTransferFailed(let code): return "USB transfer failed with code \(code)"
        case .wifiConnectionFailed: return "Wi-Fi connection to Quest failed"
        case .adbForwardingFailed(let msg): return "ADB port forwarding failed: \(msg)"
        case .discoveryTimeout: return "ALVR client discovery timed out"
        case .streamNotReady: return "Stream socket not ready"
        }
    }
}
