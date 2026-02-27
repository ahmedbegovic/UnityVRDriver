import Foundation

public struct EncoderConfiguration: Sendable {
    public var width: Int
    public var height: Int
    public var frameRate: Int
    public var bitrate: Int
    public var codec: VideoCodec
    public var profile: VideoProfile
    public var sliceMode: SliceMode

    public init(
        width: Int = 4128,
        height: Int = 2208,
        frameRate: Int = 90,
        bitrate: Int = 150_000_000,
        codec: VideoCodec = .h264,
        profile: VideoProfile = .high,
        sliceMode: SliceMode = .perEye
    ) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.bitrate = bitrate
        self.codec = codec
        self.profile = profile
        self.sliceMode = sliceMode
    }

    public enum VideoCodec: Sendable {
        case h264
        case hevc
    }

    public enum VideoProfile: Sendable {
        case baseline
        case main
        case high
    }

    public enum SliceMode: Sendable {
        case single
        case perEye
    }

    /// Configuration optimized for USB (higher bitrate).
    public static func forUSB() -> EncoderConfiguration {
        EncoderConfiguration(bitrate: 200_000_000)
    }

    /// Configuration optimized for Wi-Fi (lower bitrate, adaptive).
    public static func forWiFi() -> EncoderConfiguration {
        EncoderConfiguration(bitrate: 100_000_000)
    }

    /// Per-eye resolution derived from total width.
    public var eyeWidth: Int { width / 2 }
    public var eyeHeight: Int { height }
}

public enum EncoderError: Error, LocalizedError {
    case creationFailed(Int32)
    case encodingFailed(Int32)
    case invalidPixelBuffer
    case sessionNotConfigured

    public var errorDescription: String? {
        switch self {
        case .creationFailed(let status): return "Encoder creation failed: \(status)"
        case .encodingFailed(let status): return "Encoding failed: \(status)"
        case .invalidPixelBuffer: return "Invalid pixel buffer"
        case .sessionNotConfigured: return "Encoder session not configured"
        }
    }
}
