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
    private var forceNextIDR = true  // First frame must be IDR with SPS/PPS
    private var encodeCallCount: UInt64 = 0
    private var callbackCount: UInt64 = 0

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

        // H.264 hardware encoder limit: max 4096 pixels on any dimension
        let encodeWidth = config.width
        let encodeHeight = config.height
        if config.codec == .h264 && (encodeWidth > 4096 || encodeHeight > 4096) {
            logger.error("⚠️ H.264 encoder width \(encodeWidth)x\(encodeHeight) exceeds 4096px hardware limit! Encoding will silently fail. Use HEVC or reduce resolution.")
            throw EncoderError.creationFailed(-12902)  // kVTParameterErr
        }

        let codecName = config.codec == .h264 ? "H.264" : "HEVC"
        logger.info("Creating encoder: \(encodeWidth)x\(encodeHeight), codec=\(codecName)")

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]

        let pixelBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: encodeWidth,
            kCVPixelBufferHeightKey: encodeHeight,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]

        var compressionSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(encodeWidth),
            height: Int32(encodeHeight),
            codecType: codecType,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: pixelBufferAttrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compressionSession
        )

        guard status == noErr, let session = compressionSession else {
            logger.error("VTCompressionSessionCreate failed with status: \(status)")
            throw EncoderError.creationFailed(status)
        }
        self.session = session
        self.encodeCallCount = 0
        self.callbackCount = 0
        self.forceNextIDR = true  // Ensure first frame is IDR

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

        encodeCallCount += 1
        let frameNum = encodeCallCount
        let isIDR = !frameProperties.isEmpty

        // Log first few encode attempts for debugging
        if frameNum <= 5 {
            let pbWidth = CVPixelBufferGetWidth(pixelBuffer)
            let pbHeight = CVPixelBufferGetHeight(pixelBuffer)
            let hasIOSurface = CVPixelBufferGetIOSurface(pixelBuffer) != nil
            logger.info("Encode #\(frameNum): \(pbWidth)x\(pbHeight), IOSurface=\(hasIOSurface), IDR=\(isIDR), pts=\(presentationTime.value)")
        }

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: CMTime(value: 1, timescale: CMTimeScale(config.frameRate)),
            frameProperties: propsDict,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            self.callbackCount += 1
            if self.callbackCount <= 3 {
                self.logger.info("Encode callback #\(self.callbackCount): status=\(status), hasSampleBuffer=\(sampleBuffer != nil)")
            }
            guard status == noErr, let sampleBuffer else {
                self.logger.warning("Encode callback error: \(status)")
                return
            }
            self.onEncodedFrame?(sampleBuffer, presentationTime)
        }

        if status != noErr {
            logger.warning("VTCompressionSessionEncodeFrame failed: \(status) (frame #\(frameNum))")
        } else if frameNum <= 3 {
            logger.info("VTCompressionSessionEncodeFrame accepted frame #\(frameNum)")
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
