import Foundation
import ScreenCaptureKit
import CoreMedia
import os

/// Captures system audio output (what the user hears) for streaming to Quest.
/// Uses ScreenCaptureKit on macOS 13+ for permission-gated audio capture.
///
/// Phase 5: Full implementation using SCStream with audio-only configuration.
/// ScreenCaptureKit requires user permission on first use (System Settings > Privacy).
public final class AudioCapture: NSObject, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "audio-capture")
    private var stream: SCStream?
    private var isCapturing = false

    /// Called when a PCM audio frame is captured from system audio.
    /// Data is interleaved 32-bit float PCM at the configured sample rate.
    public var onAudioFrame: ((Data) -> Void)?

    // Audio format configuration
    private let sampleRate: Int = 48000
    private let channelCount: Int = 2

    public override init() {
        super.init()
    }

    /// Start capturing system audio via ScreenCaptureKit.
    /// This will prompt the user for screen recording permission if not already granted.
    public func startCapture() async throws {
        guard !isCapturing else { return }

        logger.info("Starting system audio capture via ScreenCaptureKit")

        // Get available content (required to build a content filter)
        let availableContent = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )

        // Create a filter that captures the entire display (we only want audio)
        guard let display = availableContent.displays.first else {
            logger.error("No displays available for audio capture")
            throw AudioCaptureError.noDisplayAvailable
        }

        // Filter: capture entire display but we only use the audio stream
        let filter = SCContentFilter(display: display, excludingWindows: [])

        // Configure stream for audio-only capture
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = false
        config.sampleRate = sampleRate
        config.channelCount = channelCount

        // Minimize video overhead since we only need audio
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1) // 1 fps minimum

        // Create and start the stream
        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: .global(qos: .userInteractive))

        try await scStream.startCapture()
        self.stream = scStream
        isCapturing = true

        logger.info("System audio capture started: \(self.sampleRate)Hz, \(self.channelCount)ch")
    }

    /// Stop system audio capture.
    public func stopCapture() {
        guard isCapturing else { return }

        Task {
            try? await stream?.stopCapture()
            stream = nil
            isCapturing = false
            logger.info("System audio capture stopped")
        }
    }
}

// MARK: - SCStreamOutput (audio sample delivery)

extension AudioCapture: SCStreamOutput {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, isCapturing else { return }

        // Extract audio data from the CMSampleBuffer
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var length = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer)

        guard status == kCMBlockBufferNoErr, let ptr = dataPointer, length > 0 else { return }

        let audioData = Data(bytes: ptr, count: length)
        onAudioFrame?(audioData)
    }
}

// MARK: - SCStreamDelegate

extension AudioCapture: SCStreamDelegate {
    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        logger.error("SCStream stopped with error: \(error.localizedDescription)")
        isCapturing = false
    }
}

// MARK: - Errors

public enum AudioCaptureError: Error, LocalizedError {
    case noDisplayAvailable
    case permissionDenied
    case captureStartFailed(Error)

    public var errorDescription: String? {
        switch self {
        case .noDisplayAvailable: return "No display available for audio capture"
        case .permissionDenied: return "Screen recording permission denied"
        case .captureStartFailed(let error): return "Audio capture failed: \(error.localizedDescription)"
        }
    }
}
