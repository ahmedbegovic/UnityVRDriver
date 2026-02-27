import Foundation
import AVFoundation
import os

/// Manages bidirectional audio streaming between Mac and Quest.
/// - Game audio: captured from Mac system output, encoded with Opus, sent to Quest
/// - Microphone: received from Quest as Opus, decoded, injected into Mac audio input
public final class AudioEngine: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "audio")

    private let sampleRate: Double = 48000
    private let channels: AVAudioChannelCount = 2
    private let frameDuration: Double = 0.010 // 10ms frames

    private var captureEngine: AVAudioEngine?
    private var playbackEngine: AVAudioEngine?
    private var isRunning = false

    /// Called when an encoded audio frame is ready to send to Quest.
    public var onAudioCaptured: ((Data) -> Void)?

    public init() {}

    // MARK: - Lifecycle

    public func start() throws {
        logger.info("Starting audio engine: \(self.sampleRate)Hz, \(self.channels)ch, \(self.frameDuration * 1000)ms frames")

        try startCapture()
        try startPlayback()
        isRunning = true
    }

    public func stop() {
        captureEngine?.stop()
        playbackEngine?.stop()
        isRunning = false
        logger.info("Audio engine stopped")
    }

    // MARK: - Receiving audio from Quest

    /// Feed Opus-encoded microphone data from Quest for playback on Mac.
    public func receiveMicData(_ data: Data) {
        // In production: decode Opus -> PCM, schedule on playback engine
        // For now, this is a stub for the audio pipeline
    }

    // MARK: - Private

    private func startCapture() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: channels
        )!

        let framesPerBuffer = AVAudioFrameCount(sampleRate * frameDuration)

        inputNode.installTap(onBus: 0, bufferSize: framesPerBuffer, format: format) { [weak self] buffer, _ in
            guard let self, self.isRunning else { return }

            // Convert PCM buffer to Data
            guard let channelData = buffer.floatChannelData else { return }
            let frameCount = Int(buffer.frameLength)
            let byteCount = frameCount * Int(self.channels) * MemoryLayout<Float>.size

            let data = Data(bytes: channelData[0], count: byteCount)

            // In production: encode with Opus before sending
            self.onAudioCaptured?(data)
        }

        engine.prepare()
        try engine.start()
        captureEngine = engine

        logger.info("Audio capture started")
    }

    private func startPlayback() throws {
        let engine = AVAudioEngine()
        // Playback engine is prepared but audio is scheduled on-demand
        // when receiveMicData() is called
        engine.prepare()
        try engine.start()
        playbackEngine = engine

        logger.info("Audio playback engine ready")
    }
}
