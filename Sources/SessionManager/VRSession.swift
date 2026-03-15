import Foundation
import CoreMedia
import os
import QuestTransport
import VideoEncoder
import MetalRenderer
import TrackingSystem
import AudioPipeline

/// The main entry point for VR streaming. Orchestrates all subsystems:
/// transport, tracking, rendering, encoding, audio, and latency optimization.
///
/// Supports two protocol modes:
/// - ALVR (default): Compatible with ALVR Quest client APK. Uses TCP control + UDP stream.
/// - Legacy QLNK: Custom protocol via raw USB transport (development/testing).
///
/// Phase 3: Dynamic pipeline latency feedback → PosePredictor, adaptive bitrate,
///           GPU completion callbacks for latency measurement.
/// Phase 5: Audio pipeline integration (capture + Opus + playback).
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

    // Audio subsystem (Phase 5)
    private let audioCapture: AudioCapture
    private let audioCodec: AudioCodec
    private let audioPlayback: AudioPlayback

    // ALVR transport
    private var connectionManager: ALVRConnectionManager?

    // Legacy transport (for QLNK protocol)
    private let legacyTransportManager: TransportManager
    private let legacyPacketizer: FramePacketizer

    private var frameIndex: UInt64 = 0
    private var framesSent: UInt64 = 0
    private var framesEncoded: UInt64 = 0
    private var renderErrors: UInt64 = 0
    private var isStreaming = false

    // Async encode: stores per-frame metadata so the GPU completion callback
    // can dispatch encoding without blocking the render loop.
    private var pendingEncodes: [UInt64: (textureIndex: Int, poseTimestamp: UInt64)] = [:]
    private let pendingEncodesLock = NSLock()
    private let encodeQueue = DispatchQueue(label: "com.questlink.encode")

    // Legacy send: latest-frame-wins pattern replaces the old chained-task
    // serialization that caused transport backpressure to stall the pipeline.
    private var pendingLegacyFrame: (packets: [VideoFramePacket], frameIndex: UInt64)?
    private let pendingFrameLock = NSLock()
    private var legacySendLoopTask: Task<Void, Never>?

    // Pipeline latency estimate (updated dynamically from LatencyTracker)
    private var estimatedPipelineLatencyNanos: UInt64 = 15_000_000 // 15ms initial

    // Bitrate update interval tracking
    private var lastBitrateUpdateFrame: UInt64 = 0
    private let bitrateUpdateIntervalFrames: UInt64 = 90 // ~1 second at 90Hz

    // Cached timebase info
    private let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    public private(set) var state: ConnectionState = .disconnected

    /// Human-readable connection state for UI display.
    public var stateDescription: String {
        switch state {
        case .disconnected: return "Disconnected"
        case .discovering: return "Waiting for Quest..."
        case .connecting: return "Connecting..."
        case .configuring: return "Configuring..."
        case .streaming: return "Streaming"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    /// Published statistics for UI display.
    public var statistics: SessionStatistics {
        let latency = latencyTracker.averageLatencies
        return SessionStatistics(
            fps: Double(configuration.refreshRate),
            renderLatencyMs: latency.renderMs,
            encodeLatencyMs: latency.encodeMs,
            endToEndLatencyMs: latency.endToEndMs,
            bitrateKbps: Double(bitrateController.bitrate) / 1000.0,
            frameIndex: frameIndex,
            framesSent: framesSent,
            framesEncoded: framesEncoded,
            renderErrors: renderErrors,
            connectionHealthScore: errorRecovery.healthScore,
            qualityLevel: errorRecovery.currentQualityLevel,
            consecutiveErrors: errorRecovery.errorCount,
            audioEnabled: isStreaming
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

        // Audio subsystem
        self.audioCapture = AudioCapture()
        self.audioCodec = AudioCodec()
        self.audioPlayback = AudioPlayback()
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

                    // Wire GPU completion callback: latency tracking + async encode dispatch
                    self.renderer.onGPUComplete = { [weak self] frameIdx, gpuNanos in
                        guard let self else { return }
                        self.latencyTracker.recordGPUTime(frameIndex: frameIdx, gpuNanos: gpuNanos)
                        self.renderer.frameCapture.markAvailable(index: Int(frameIdx % 3))
                        self.dispatchEncode(frameIndex: frameIdx)
                    }

                    // Wire encoder output to ALVR packetizer
                    self.videoEncoder.onEncodedFrame = { [weak self] sampleBuffer, presentationTime in
                        self?.handleALVREncodedFrame(sampleBuffer, presentationTime: presentationTime)
                    }

                    // Start audio pipeline (Phase 5)
                    self.startAudioPipeline(manager: manager)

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

        // Wire GPU completion callback: latency tracking + async encode dispatch
        renderer.onGPUComplete = { [weak self] frameIdx, gpuNanos in
            guard let self else { return }
            self.latencyTracker.recordGPUTime(frameIndex: frameIdx, gpuNanos: gpuNanos)
            self.renderer.frameCapture.markAvailable(index: Int(frameIdx % 3))
            self.dispatchEncode(frameIndex: frameIdx)
        }

        videoEncoder.onEncodedFrame = { [weak self] sampleBuffer, presentationTime in
            self?.handleLegacyEncodedFrame(sampleBuffer, presentationTime: presentationTime)
        }

        startLegacyTrackingReceiver()
        try await performLegacyTimeSync(rounds: 10)

        state = .streaming
        isStreaming = true
        startLegacySendLoop()
        logger.info("Legacy session started — streaming at \(self.configuration.refreshRate)Hz")
        await runRenderLoop()
    }

    // MARK: - TCP Server Mode (Quest Companion App)

    /// Start a TCP server that waits for the Quest companion app to connect
    /// via ADB reverse port forwarding. Run `adb reverse tcp:9944 tcp:9944` first.
    public func startTCPServer() async throws {
        logger.info("Starting TCP server mode — waiting for Quest companion app...")
        state = .discovering

        try await legacyTransportManager.listenForConnection()
        state = .connecting

        try await legacyTransportManager.performHandshake()
        state = .configuring

        // Send config and wait for ack (negotiation may return empty config for ack-only)
        do {
            _ = try await legacyTransportManager.negotiate(config: configuration.toConfigPacket())
        } catch {
            logger.warning("Config negotiation returned error (continuing): \(error.localizedDescription)")
        }

        try videoEncoder.configure()
        try renderer.configure(
            eyeWidth: configuration.eyeWidth,
            eyeHeight: configuration.eyeHeight
        )

        renderer.onGPUComplete = { [weak self] frameIdx, gpuNanos in
            guard let self else { return }
            self.latencyTracker.recordGPUTime(frameIndex: frameIdx, gpuNanos: gpuNanos)
            self.renderer.frameCapture.markAvailable(index: Int(frameIdx % 3))
            self.dispatchEncode(frameIndex: frameIdx)
        }

        videoEncoder.onEncodedFrame = { [weak self] sampleBuffer, presentationTime in
            self?.handleLegacyEncodedFrame(sampleBuffer, presentationTime: presentationTime)
        }

        startLegacyTrackingReceiver()
        try await performLegacyTimeSync(rounds: 5)

        state = .streaming
        isStreaming = true
        startLegacySendLoop()
        logger.info("TCP server session started — streaming to Quest at \(self.configuration.refreshRate)Hz")
        await runRenderLoop()
    }

    // MARK: - Loopback Test Mode

    /// Start a loopback test that runs the render + encode pipeline without a Quest connection.
    /// Useful for verifying Metal rendering and VideoToolbox encoding work on the dev machine.
    public func startLoopback() async throws {
        logger.info("Starting loopback test mode...")

        try videoEncoder.configure()
        try renderer.configure(
            eyeWidth: configuration.eyeWidth,
            eyeHeight: configuration.eyeHeight
        )

        renderer.onGPUComplete = { [weak self] frameIdx, gpuNanos in
            guard let self else { return }
            self.latencyTracker.recordGPUTime(frameIndex: frameIdx, gpuNanos: gpuNanos)
            self.renderer.frameCapture.markAvailable(index: Int(frameIdx % 3))
            self.dispatchEncode(frameIndex: frameIdx)
        }

        // In loopback mode, just record encode completion (don't send anywhere)
        videoEncoder.onEncodedFrame = { [weak self] sampleBuffer, presentationTime in
            guard let self else { return }
            let currentFrame = UInt64(presentationTime.value)
            self.latencyTracker.recordEncodeEnd(frameIndex: currentFrame)
            self.latencyTracker.recordSendTime(frameIndex: currentFrame)
            self.bitrateController.reportFrameDelivered(rtt: 0.005) // Simulated 5ms RTT
        }

        state = .streaming
        isStreaming = true
        logger.info("Loopback test running at \(self.configuration.refreshRate)Hz")
        await runRenderLoop()
    }

    public func stop() async {
        isStreaming = false
        state = .disconnected

        // Stop legacy send loop
        legacySendLoopTask?.cancel()
        legacySendLoopTask = nil

        // Stop audio
        audioCapture.stopCapture()
        audioPlayback.stop()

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

            // Phase 3: Update pipeline latency estimate from LatencyTracker
            estimatedPipelineLatencyNanos = latencyTracker.estimatedPipelineLatencyNanos

            // Phase 3: Feed dynamic latency into PosePredictor
            let pipelineSeconds = Float(estimatedPipelineLatencyNanos) / 1_000_000_000.0
            trackingManager.posePredictor.updateMaxPrediction(seconds: pipelineSeconds)

            // Predict pose for when this frame will be displayed
            let displayTime = frameStart + estimatedPipelineLatencyNanos
            let pose = trackingManager.predictedPose(displayTime: displayTime)

            // Render stereo frame — encoding is dispatched asynchronously
            // from the GPU completion callback, not blocked here.
            do {
                let frameResult = try renderer.renderStereoFrame(pose: pose, frameIndex: currentFrame)
                latencyTracker.recordRenderEnd(frameIndex: currentFrame)

                // Store metadata for the GPU completion callback to use when encoding
                pendingEncodesLock.lock()
                pendingEncodes[currentFrame] = (textureIndex: frameResult.textureIndex, poseTimestamp: pose.timestamp)
                pendingEncodesLock.unlock()
            } catch {
                renderErrors += 1
                bitrateController.reportFrameDropped()
                if renderErrors <= 5 || renderErrors % 100 == 0 {
                    logger.warning("Frame \(currentFrame) render failed (\(self.renderErrors) total): \(error.localizedDescription)")
                }
            }

            // Phase 3: Periodic adaptive bitrate update
            if currentFrame - lastBitrateUpdateFrame >= bitrateUpdateIntervalFrames {
                lastBitrateUpdateFrame = currentFrame
                let newBitrate = bitrateController.update()
                videoEncoder.updateBitrate(newBitrate)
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

    // MARK: - Audio Pipeline (Phase 5)

    private func startAudioPipeline(manager: ALVRConnectionManager) {
        // Setup Opus codec
        do {
            try audioCodec.setupEncoder()
            try audioCodec.setupDecoder()
        } catch {
            logger.warning("Audio codec setup failed: \(error.localizedDescription)")
            return
        }

        // Start system audio capture → Opus encode → send to Quest
        audioCapture.onAudioFrame = { [weak self] pcmData in
            guard let self else { return }
            if let opusData = self.audioCodec.encode(pcmData: pcmData) {
                // Send encoded audio to Quest via stream socket
                var writer = BincodeWriter(capacity: 2 + opusData.count)
                writer.writeU16(ALVRStreamID.audio.rawValue)
                writer.writeRaw(opusData)
                manager.sendStreamData(writer.data)
            }
        }

        Task {
            do {
                try await audioCapture.startCapture()
            } catch {
                logger.warning("Audio capture failed to start: \(error.localizedDescription)")
            }
        }

        // Start mic playback (Quest mic → Mac speakers)
        do {
            try audioPlayback.start()
        } catch {
            logger.warning("Audio playback failed to start: \(error.localizedDescription)")
        }
    }

    /// Handle incoming audio data from Quest (microphone).
    func handleALVRAudio(_ data: Data) {
        if let pcmData = audioCodec.decode(opusData: data) {
            audioPlayback.schedulePCMBuffer(pcmData)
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

        let sendStart = mach_absolute_time()
        for shard in shards {
            manager.sendStreamData(shard)
        }
        let sendElapsed = mach_absolute_time() - sendStart
        let sendRTT = Double(machToNanos(sendElapsed)) / 1_000_000_000.0

        latencyTracker.recordSendTime(frameIndex: currentFrame)
        bitrateController.reportFrameDelivered(rtt: sendRTT)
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
        framesEncoded += 1
        latencyTracker.recordEncodeEnd(frameIndex: currentFrame)

        if framesEncoded == 1 {
            logger.info("First encoded frame! frameIndex=\(currentFrame)")
        }

        let packets = legacyPacketizer.packetize(
            sampleBuffer: sampleBuffer,
            frameIndex: currentFrame,
            poseTimestamp: trackingManager.currentHeadPose.timestamp,
            sequenceBase: UInt32(currentFrame * 100)
        )

        if packets.isEmpty {
            logger.warning("Frame \(currentFrame): packetizer returned 0 packets")
            return
        }

        // Latest-frame-wins: store this frame and let the send loop pick it up.
        // If a newer frame arrives before the previous one finishes sending,
        // the stale frame is dropped — keeping latency bounded.
        pendingFrameLock.lock()
        pendingLegacyFrame = (packets: packets, frameIndex: currentFrame)
        pendingFrameLock.unlock()
    }

    /// Persistent send loop that drains the latest pending legacy frame.
    /// Drops stale frames instead of queuing them, preventing transport
    /// backpressure from stalling the render pipeline.
    private func startLegacySendLoop() {
        legacySendLoopTask = Task { [weak self] in
            while let self, self.isStreaming {
                // Grab the latest pending frame (if any)
                self.pendingFrameLock.lock()
                let frame = self.pendingLegacyFrame
                self.pendingLegacyFrame = nil
                self.pendingFrameLock.unlock()

                guard let frame else {
                    // No frame ready — yield briefly and check again
                    try? await Task.sleep(nanoseconds: 1_000_000) // 1ms
                    continue
                }

                let sendStart = mach_absolute_time()
                for packet in frame.packets {
                    let wireData = packet.serialize()
                    do {
                        try await self.legacyTransportManager.sendPacket(
                            type: .videoFrame,
                            payload: wireData,
                            channel: .video,
                            priority: .normal
                        )
                    } catch {
                        let action = self.errorRecovery.handleTransportError(error)
                        switch action {
                        case .requestIDR:
                            if self.errorRecovery.shouldRequestIDR() {
                                self.videoEncoder.forceIDR()
                            }
                        case .reconnect:
                            self.logger.warning("Reconnection needed")
                        case .reconnectWithBackoff(let delay):
                            self.logger.warning("Reconnection with backoff: \(delay)s")
                            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        case .abort:
                            self.logger.error("Too many errors, stopping session")
                            await self.stop()
                            return
                        }
                    }
                }
                let sendElapsed = mach_absolute_time() - sendStart
                let sendRTT = Double(self.machToNanos(sendElapsed)) / 1_000_000_000.0
                self.framesSent += 1
                self.latencyTracker.recordSendTime(frameIndex: frame.frameIndex)
                self.bitrateController.reportFrameDelivered(rtt: sendRTT)
                self.errorRecovery.reportSuccess()
            }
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

    // MARK: - Async Encode (dispatched from GPU completion callback)

    /// Called from `onGPUComplete` to encode the frame on a serial queue,
    /// keeping Metal's completion handler unblocked.
    private func dispatchEncode(frameIndex: UInt64) {
        pendingEncodesLock.lock()
        guard let encodeInfo = pendingEncodes.removeValue(forKey: frameIndex) else {
            pendingEncodesLock.unlock()
            return
        }
        pendingEncodesLock.unlock()

        let pixelBuffer = renderer.frameCapture.pixelBuffer(at: encodeInfo.textureIndex)
        let pts = CMTime(value: Int64(frameIndex), timescale: CMTimeScale(configuration.refreshRate))
        encodeQueue.async { [weak self] in
            self?.videoEncoder.encode(
                pixelBuffer: pixelBuffer,
                presentationTime: pts,
                poseTimestamp: encodeInfo.poseTimestamp
            )
        }
    }

    // MARK: - Helpers

    private func machToNanos(_ ticks: UInt64) -> UInt64 {
        ticks * UInt64(timebaseInfo.numer) / UInt64(timebaseInfo.denom)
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

    // Pipeline diagnostics
    public let framesSent: UInt64
    public let framesEncoded: UInt64
    public let renderErrors: UInt64

    // Error recovery stats
    public let connectionHealthScore: Double
    public let qualityLevel: ErrorRecovery.QualityLevel
    public let consecutiveErrors: Int

    // Audio stats
    public let audioEnabled: Bool

    public static let zero = SessionStatistics(
        fps: 0, renderLatencyMs: 0, encodeLatencyMs: 0,
        endToEndLatencyMs: 0, bitrateKbps: 0, frameIndex: 0,
        framesSent: 0, framesEncoded: 0, renderErrors: 0,
        connectionHealthScore: 1.0, qualityLevel: .full,
        consecutiveErrors: 0, audioEnabled: false
    )
}
