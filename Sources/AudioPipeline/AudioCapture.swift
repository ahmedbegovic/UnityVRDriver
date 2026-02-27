import Foundation
import os

/// Captures system audio output (what the user hears) for streaming to Quest.
/// Uses ScreenCaptureKit on macOS 13+ for permission-gated audio capture.
public final class AudioCapture: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "audio-capture")
    private var isCapturing = false

    public var onAudioFrame: ((Data) -> Void)?

    public init() {}

    public func startCapture() async throws {
        logger.info("Starting system audio capture via ScreenCaptureKit")
        isCapturing = true
        // ScreenCaptureKit implementation deferred to Phase 5
        // SCStreamConfiguration with capturesAudio = true
    }

    public func stopCapture() {
        isCapturing = false
        logger.info("System audio capture stopped")
    }
}
