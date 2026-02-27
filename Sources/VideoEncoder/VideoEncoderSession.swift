import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import os

/// Hardware-accelerated H.264/HEVC encoder using Apple's VideoToolbox.
/// Configured for ultra-low-latency VR streaming.
public final class VideoEncoderSession: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "encoder")
    private var session: VTCompressionSession?
    private let config: EncoderConfiguration
    private var forceNextIDR = false

    /// Called when an encoded frame is ready. Delivers CMSampleBuffer + presentation time.
    public var onEncodedFrame: ((CMSampleBuffer, CMTime) -> Void)?

    public init(config: EncoderConfiguration = .forUSB()) {
        self.config = config
    }

    deinit {
        if let session {
            VTCompressionSessionInvalidate(session)
        }
    }

    // MARK: - Configuration

    public func configure() throws {
        let codecType: CMVideoCodecType
        switch config.codec {
        case .h264: codecType = kCMVideoCodecType_H264
        case .hevc: codecType = kCMVideoCodecType_HEVC
        }

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]

        let pixelBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: config.width,
            kCVPixelBufferHeightKey: config.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]

        var compressionSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(config.width),
            height: Int32(config.height),
            codecType: codecType,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: pixelBufferAttrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compressionSession
        )

        guard status == noErr, let session = compressionSession else {
            throw EncoderError.creationFailed(status)
        }
        self.session = session

        // Ultra-low-latency configuration
        setProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        setProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        setProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        setProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 300 as CFNumber)
        setProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: Double(config.frameRate) as CFNumber)
        setProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: config.bitrate as CFNumber)

        // Profile level
        let profileLevel: CFString
        switch (config.codec, config.profile) {
        case (.h264, .baseline): profileLevel = kVTProfileLevel_H264_Baseline_AutoLevel
        case (.h264, .main): profileLevel = kVTProfileLevel_H264_Main_AutoLevel
        case (.h264, .high): profileLevel = kVTProfileLevel_H264_High_AutoLevel
        case (.hevc, _): profileLevel = kVTProfileLevel_HEVC_Main_AutoLevel
        }
        setProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profileLevel)

        // Data rate limits for burst control
        // [bytesPerSecond, seconds] — allow burst up to 2x bitrate in 1 second
        let dataRateLimit: [Int] = [config.bitrate * 2 / 8, 1]
        setProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimit as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(session)
        logger.info("Encoder configured: \(self.config.width)x\(self.config.height) @ \(self.config.frameRate)fps, \(self.config.bitrate / 1_000_000)Mbps")
    }

    // MARK: - Encoding

    /// Encode a single frame. Called from the render loop at the Quest's refresh rate.
    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, poseTimestamp: UInt64) {
        guard let session else {
            logger.error("Encode called before configure()")
            return
        }

        var frameProperties: [CFString: Any] = [:]

        if forceNextIDR {
            frameProperties[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
            forceNextIDR = false
        }

        let propsDict: CFDictionary? = frameProperties.isEmpty ? nil : frameProperties as CFDictionary

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: CMTime(value: 1, timescale: CMTimeScale(config.frameRate)),
            frameProperties: propsDict,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else {
                self?.logger.warning("Encode callback error: \(status)")
                return
            }
            self?.onEncodedFrame?(sampleBuffer, presentationTime)
        }

        if status != noErr {
            logger.warning("VTCompressionSessionEncodeFrame failed: \(status)")
        }
    }

    /// Force the next frame to be an IDR (keyframe).
    public func forceIDR() {
        forceNextIDR = true
    }

    /// Dynamically update the target bitrate at runtime (Phase 3: adaptive bitrate).
    /// Called periodically by VRSession based on BitrateController decisions.
    public func updateBitrate(_ newBitrate: Int) {
        guard let session else { return }
        setProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: newBitrate as CFNumber)
        let dataRateLimit: [Int] = [newBitrate * 2 / 8, 1]
        setProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimit as CFArray)
    }

    /// Flush any pending frames.
    public func flush() async {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    // MARK: - Private

    private func setProperty(_ session: VTCompressionSession, key: CFString, value: CFTypeRef) {
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr {
            logger.warning("Failed to set \(key): \(status)")
        }
    }
}
