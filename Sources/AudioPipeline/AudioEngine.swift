import Foundation
import AVFoundation
import os

/// Manages bidirectional audio streaming between Mac and Quest.
/// - Game audio: captured from Mac system output, encoded with Opus, sent to Quest
/// - Microphone: received from Quest as Opus, decoded, injected into Mac audio input
///
/// Phase 5: Full integration with AudioCapture (ScreenCaptureKit),
/// AudioCodec (Opus via AudioToolbox), and AudioPlayback.
public final class AudioEngine: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "audio")

    private let sampleRate: Double = 48000
    private let channels: AVAudioChannelCount = 2
    private let frameDuration: Double = 0.010 // 10ms frames

    // Components
    private let audioCapture = AudioCapture()
    private let audioCodec: AudioCodec
    private let audioPlayback = AudioPlayback()

    private var isRunning = false

    /// Called when an encoded Opus audio frame is ready to send to Quest.
    public var onEncodedAudio: ((Data) -> Void)?

    public init(sampleRate: Double = 48000, channels: UInt32 = 2, bitrate: UInt32 = 128_000) {
        self.audioCodec = AudioCodec(sampleRate: sampleRate, channels: channels, bitrate: bitrate)
    }

    // MARK: - Lifecycle

    public func start() throws {
        logger.info("Starting audio engine: \(self.sampleRate)Hz, \(self.channels)ch, \(self.frameDuration * 1000)ms frames")

        // Setup Opus encoder and decoder
        try audioCodec.setupEncoder()
        try audioCodec.setupDecoder()

        // Wire capture → encode → send
        audioCapture.onAudioFrame = { [weak self] pcmData in
            guard let self, self.isRunning else { return }
            if let opusData = self.audioCodec.encode(pcmData: pcmData) {
                self.onEncodedAudio?(opusData)
            }
        }

        // Start system audio capture
        Task {
            do {
                try await audioCapture.startCapture()
            } catch {
                logger.warning("System audio capture failed: \(error.localizedDescription)")
                logger.info("Falling back to mic input capture")
                try? startMicCapture()
            }
        }

        // Start playback engine for Quest mic audio
        try audioPlayback.start()

        isRunning = true
        logger.info("Audio engine started")
    }

    public func stop() {
        isRunning = false
        audioCapture.stopCapture()
        audioPlayback.stop()
        logger.info("Audio engine stopped")
    }

    // MARK: - Receiving audio from Quest

    /// Feed Opus-encoded microphone data from Quest for playback on Mac.
    public func receiveMicData(_ data: Data) {
        guard isRunning else { return }

        // Decode Opus → PCM
        guard let pcmData = audioCodec.decode(opusData: data) else {
            logger.debug("Failed to decode Quest mic audio")
            return
        }

        // Schedule for playback
        audioPlayback.schedulePCMBuffer(pcmData)
    }

    // MARK: - Fallback Mic Capture

    /// Fallback: capture from system mic input if ScreenCaptureKit is unavailable.
    private var captureEngine: AVAudioEngine?

    private func startMicCapture() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: channels
        )!

        let framesPerBuffer = AVAudioFrameCount(sampleRate * frameDuration)

        inputNode.installTap(onBus: 0, bufferSize: framesPerBuffer, format: format) { [weak self] buffer, _ in
            guard let self, self.isRunning else { return }

            guard let channelData = buffer.floatChannelData else { return }
            let frameCount = Int(buffer.frameLength)
            let byteCount = frameCount * Int(self.channels) * MemoryLayout<Float>.size

            let data = Data(bytes: channelData[0], count: byteCount)

            // Encode with Opus before sending
            if let opusData = self.audioCodec.encode(pcmData: data) {
                self.onEncodedAudio?(opusData)
            }
        }

        engine.prepare()
        try engine.start()
        captureEngine = engine
        logger.info("Mic input capture started (fallback)")
    }
}
