import Foundation
import CoreMedia
import os
import QuestTransport
import VideoEncoder
import MetalRenderer
import TrackingSystem
import AudioPipeline

/// The main entry point for VR streaming. Orchestrates all subsystems:
/// transport, tracking, rendering, encoding, and audio.
///
/// Supports two protocol modes:
/// - ALVR (default): Compatible with ALVR Quest client APK. Uses TCP control + UDP stream.
/// - Legacy QLNK: Custom protocol via raw USB transport (development/testing).
public final class VRSession: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "session")

    public let configuration: SessionConfiguration

    // Subsystems
    private let trackingManager: TrackingManager
    private let videoEncoder: VideoEncoderSession
    private let alvrPacketizer: ALVRVideoPacketizer
    private let renderer: Renderer
    private let latencyTracker: LatencyTracker
    private let errorRecovery: ErrorRecovery
    private let bitrateController: BitrateController

    // ALVR transport
    private var connectionManager: ALVRConnectionManager?

    // Legacy transport (for QLNK protocol)
    private let legacyTransportManager: TransportManager
    private let legacyPacketizer: FramePacketizer

    private var frameIndex: UInt64 = 0
    private var isStreaming = false

    // Pipeline latency estimate (updated dynamically)
    private var estimatedPipelineLatencyNanos: UInt64 = 15_000_000 // 15ms initial

    public private(set) var state: ConnectionState = .disconnected

    /// Published statistics for UI display.
    public var statistics: SessionStatistics {
        let latency = latencyTracker.averageLatencies
        return SessionStatistics(
            fps: Double(configuration.refreshRate),
            renderLatencyMs: latency.renderMs,
            encodeLatencyMs: latency.encodeMs,
            endToEndLatencyMs: latency.endToEndMs,
            bitrateKbps: Double(bitrateController.bitrate) / 1000.0,
            frameIndex: frameIndex
        )
    }

    public init(configuration: SessionConfiguration = SessionConfiguration()) throws {
        self.configuration = configuration
        self.trackingManager = TrackingManager()
        self.videoEncoder = VideoEncoderSession(config: configuration.toEncoderConfig())
        self.alvrPacketizer = ALVRVideoPacketizer(
            maxShardPayload: ALVRConstants.maxShardPayload
        )
        self.renderer = try Renderer()
        self.latencyTracker = LatencyTracker()
        self.errorRecovery = ErrorRecovery()
        self.bitrateController = BitrateController(
            initialBitrate: configuration.bitrateKbps * 1000
        )
        self.legacyTransportManager = TransportManager()
        self.legacyPacketizer = FramePacketizer(
            maxPayloadSize: configuration.preferUSB ? 16 * 1024 : 1200
        )
    }

    // MARK: - ALVR Session Lifecycle

    /// Start a streaming session using the ALVR protocol.
    /// This is the primary method — compatible with ALVR Quest client APK.
    public func start() async throws {
        let mode: ALVRConnectionManager.TransportMode = configuration.preferUSB ? .usb : .wifi
        try await startALVR(mode: mode)
    }

    /// Start streaming via ALVR protocol with the specified transport mode.
    public func startALVR(mode: ALVRConnectionManager.TransportMode) async throws {
        logger.info("Starting ALVR VR session (mode: \(String(describing: mode)))...")
        state = .discovering

        let manager = ALVRConnectionManager(mode: mode)
        self.connectionManager = manager

        // Wire up callbacks
        manager.onTrackingReceived = { [weak self] data in
            self?.handleALVRTracking(data)
        }

        manager.onIDRRequested = { [weak self] in
            self?.videoEncoder.forceIDR()
        }

        // Use a continuation to wait for streaming-ready
        let streamReady: Void = try await withCheckedThrowingContinuation { continuation in
            manager.onStreamingReady = {
                continuation.resume()
            }

            manager.onStateChanged = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .idle, .listening:
                    self.state = .discovering
                case .clientDiscovered:
                    self.state = .connecting
                case .handshaking, .configuring, .waitingForStreamReady:
                    self.state = .configuring
                case .streaming:
                    self.state = .streaming
                case .disconnected:
                    self.state = .disconnected
                case .error(let msg):
                    self.state = .error(msg)
                    continuation.resume(throwing: TransportError.handshakeFailed)
                }
            }

            // Start the connection process
            Task {
                do {
                    try await manager.start()

                    // Configure encoder and renderer while waiting for client
                    try self.videoEncoder.configure()
                    try self.renderer.configure(
                        eyeWidth: self.configuration.eyeWidth,
                        eyeHeight: self.configuration.eyeHeight
                    )

                    // Wire encoder output to ALVR packetizer
                    self.videoEncoder.onEncodedFrame = { [weak self] sampleBuffer, presentationTime in
                        self?.handleALVREncodedFrame(sampleBuffer, presentationTime: presentationTime)
                    }

                    // Wait a moment for the TCP handshake to complete, then send stream config
                    try await Task.sleep(nanoseconds: 1_000_000_000)

                    // Extract encoder config data (SPS/PPS) if available
                    let streamConfig = ALVRConnectionManager.StreamConfig(
                        codec: self.configuration.codec == .h264 ? .h264 : .hevc,
                        width: UInt32(self.configuration.eyeWidth * 2),
                        height: UInt32(self.configuration.eyeHeight),
                        refreshRate: UInt32(self.configuration.refreshRate),
                        bitrateMbps: UInt32(self.configuration.bitrateKbps / 1000),
                        encoderConfigData: self.alvrPacketizer.encoderConfigData
                    )
                    manager.configureAndStartStream(streamConfig)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        _ = streamReady

        // Begin the render loop
        isStreaming = true
        logger.info("ALVR session ready — streaming at \(self.configuration.refreshRate)Hz")
        await runRenderLoop()
    }

    // MARK: - Legacy Session (QLNK protocol)

    /// Start a streaming session using the legacy QLNK custom protocol.
    /// Used for development/testing without ALVR Quest client.
    public func startLegacy() async throws {
        logger.info("Starting legacy (QLNK) VR session...")
        state = .discovering

        try await legacyTransportManager.discover()
        state = .connecting

        try await legacyTransportManager.performHandshake()
        state = .configuring

        _ = try await legacyTransportManager.negotiate(config: configuration.toConfigPacket())

        try videoEncoder.configure()
        try renderer.configure(
            eyeWidth: configuration.eyeWidth,
            eyeHeight: configuration.eyeHeight
        )

        videoEncoder.onEncodedFrame = { [weak self] sampleBuffer, presentationTime in
            self?.handleLegacyEncodedFrame(sampleBuffer, presentationTime: presentationTime)
        }

        startLegacyTrackingReceiver()
        try await performLegacyTimeSync(rounds: 10)

        state = .streaming
        isStreaming = true
        logger.info("Legacy session started — streaming at \(self.configuration.refreshRate)Hz")
        await runRenderLoop()
    }

    public func stop() async {
        isStreaming = false
        state = .disconnected

        if let manager = connectionManager {
            await manager.stop()
            connectionManager = nil
        }

        await legacyTransportManager.disconnect()
        logger.info("VR session stopped")
    }

    // MARK: - Render Loop (shared by both protocols)

    private func runRenderLoop() async {
        let frameIntervalNanos = UInt64(1_000_000_000 / configuration.refreshRate)

        while isStreaming {
            let frameStart = mach_absolute_time()
            let currentFrame = frameIndex
            frameIndex += 1

            latencyTracker.recordRenderStart(frameIndex: currentFrame)

            // Predict pose for when this frame will be displayed
            let displayTime = frameStart + estimatedPipelineLatencyNanos
            let pose = trackingManager.predictedPose(displayTime: displayTime)

            // Render stereo frame
            do {
                let textureIndex = try renderer.renderStereoFrame(pose: pose)
                latencyTracker.recordRenderEnd(frameIndex: currentFrame)

                // Get the zero-copy pixel buffer and encode
                let pixelBuffer = renderer.frameCapture.pixelBuffer(at: textureIndex)
                let pts = CMTime(value: Int64(currentFrame), timescale: CMTimeScale(configuration.refreshRate))
                videoEncoder.encode(
                    pixelBuffer: pixelBuffer,
                    presentationTime: pts,
                    poseTimestamp: pose.timestamp
                )
            } catch {
                logger.warning("Frame \(currentFrame) render failed: \(error.localizedDescription)")
            }

            // Frame pacing: sleep until next frame time
            let elapsed = mach_absolute_time() - frameStart
            let elapsedNanos = machToNanos(elapsed)
            if elapsedNanos < frameIntervalNanos {
                let sleepNanos = frameIntervalNanos - elapsedNanos
                try? await Task.sleep(nanoseconds: sleepNanos)
            }
        }
    }

    // MARK: - ALVR Encoded Frame Handling

    private func handleALVREncodedFrame(_ sampleBuffer: CMSampleBuffer, presentationTime: CMTime) {
        let currentFrame = UInt64(presentationTime.value)
        latencyTracker.recordEncodeEnd(frameIndex: currentFrame)

        // On first IDR, extract and cache parameter sets for future client connections
        _ = alvrPacketizer.extractParameterSets(from: sampleBuffer)

        // Packetize into ALVR shards
        let shards = alvrPacketizer.packetize(
            sampleBuffer: sampleBuffer,
            frameIndex: currentFrame,
            poseTimestampNs: trackingManager.currentHeadPose.timestamp
        )

        // Send shards via UDP stream socket
        guard let manager = connectionManager else { return }

        for shard in shards {
            manager.sendStreamData(shard)
        }

        latencyTracker.recordSendTime(frameIndex: currentFrame)
        errorRecovery.reportSuccess()
    }

    // MARK: - ALVR Tracking

    private func handleALVRTracking(_ data: Data) {
        guard let parsed = ALVRTrackingParser.parse(data: data) else {
            logger.warning("Failed to parse ALVR tracking (\(data.count) bytes)")
            return
        }

        // Convert Quest timestamp to local time
        var headPose = parsed.headPose
        headPose.localTimestamp = trackingManager.timeSync.toLocalTime(headPose.timestamp)

        trackingManager.updateHeadPose(headPose)

        if let left = parsed.leftController {
            trackingManager.updateControllerState(left)
        }
        if let right = parsed.rightController {
            trackingManager.updateControllerState(right)
        }
    }

    // MARK: - Legacy Protocol Methods

    private func handleLegacyEncodedFrame(_ sampleBuffer: CMSampleBuffer, presentationTime: CMTime) {
        let currentFrame = UInt64(presentationTime.value)
        latencyTracker.recordEncodeEnd(frameIndex: currentFrame)

        let packets = legacyPacketizer.packetize(
            sampleBuffer: sampleBuffer,
            frameIndex: currentFrame,
            poseTimestamp: trackingManager.currentHeadPose.timestamp,
            sequenceBase: UInt32(currentFrame * 100)
        )

        Task {
            for packet in packets {
                let wireData = packet.serialize()
                do {
                    try await legacyTransportManager.sendPacket(
                        type: .videoFrame,
                        payload: wireData,
                        channel: .video,
                        priority: .normal
                    )
                } catch {
                    let action = errorRecovery.handleTransportError(error)
                    switch action {
                    case .requestIDR:
                        if errorRecovery.shouldRequestIDR() {
                            videoEncoder.forceIDR()
                        }
                    case .reconnect:
                        logger.warning("Reconnection needed")
                    case .abort:
                        logger.error("Too many errors, stopping session")
                        await stop()
                        return
                    }
                }
            }
            latencyTracker.recordSendTime(frameIndex: currentFrame)
            errorRecovery.reportSuccess()
        }
    }

    private func startLegacyTrackingReceiver() {
        let trackingStream = legacyTransportManager.receiveChannel(.tracking)
        Task {
            for await data in trackingStream {
                guard data.count >= QuestPacketHeader.size else { continue }
                guard let header = QuestPacketHeader.deserialize(from: data) else { continue }

                let payloadStart = QuestPacketHeader.size
                let payload = data.subdata(in: payloadStart..<data.count)
                trackingManager.processTrackingData(payload, packetType: header.type.rawValue)
            }
        }
    }

    private func performLegacyTimeSync(rounds: Int) async throws {
        for _ in 0..<rounds {
            let t1 = mach_absolute_time()
            let syncPacket = TimeSyncPacket(t1: t1)
            try await legacyTransportManager.sendPacket(
                type: .timeSync,
                payload: syncPacket.serialize(),
                channel: .stats,
                priority: .high
            )
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: - Helpers

    private func machToNanos(_ ticks: UInt64) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return ticks * UInt64(info.numer) / UInt64(info.denom)
    }
}

// MARK: - Statistics

public struct SessionStatistics: Sendable {
    public let fps: Double
    public let renderLatencyMs: Double
    public let encodeLatencyMs: Double
    public let endToEndLatencyMs: Double
    public let bitrateKbps: Double
    public let frameIndex: UInt64

    public static let zero = SessionStatistics(
        fps: 0, renderLatencyMs: 0, encodeLatencyMs: 0,
        endToEndLatencyMs: 0, bitrateKbps: 0, frameIndex: 0
    )
}
