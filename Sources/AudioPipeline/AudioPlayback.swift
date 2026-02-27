import Foundation
import AVFoundation
import os

/// Plays microphone audio received from Quest into the Mac's audio system.
public final class AudioPlayback: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "audio-playback")
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private let sampleRate: Double = 48000
    private let channels: AVAudioChannelCount = 2

    public init() {}

    public func start() throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()

        engine.attach(player)

        let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: channels
        )!
        engine.connect(player, to: engine.mainMixerNode, format: format)

        engine.prepare()
        try engine.start()
        player.play()

        self.engine = engine
        self.playerNode = player
        logger.info("Audio playback started")
    }

    public func stop() {
        playerNode?.stop()
        engine?.stop()
        logger.info("Audio playback stopped")
    }

    /// Schedule decoded PCM audio from Quest microphone for playback.
    public func schedulePCMBuffer(_ pcmData: Data) {
        guard let player = playerNode, let format = player.outputFormat(forBus: 0) as AVAudioFormat? else {
            return
        }

        let frameCount = AVAudioFrameCount(pcmData.count / (Int(channels) * MemoryLayout<Float>.size))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount

        pcmData.withUnsafeBytes { rawBuf in
            if let src = rawBuf.baseAddress, let dst = buffer.floatChannelData?[0] {
                memcpy(dst, src, pcmData.count)
            }
        }

        player.scheduleBuffer(buffer, completionHandler: nil)
    }
}
