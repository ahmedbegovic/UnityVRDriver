import Foundation
import QuestTransport
import VideoEncoder

/// User-configurable VR session settings.
public struct SessionConfiguration: Sendable {
    public var eyeWidth: Int
    public var eyeHeight: Int
    public var refreshRate: Int
    public var bitrateKbps: Int
    public var codec: Codec
    public var preferUSB: Bool

    public init(
        eyeWidth: Int = 2064,
        eyeHeight: Int = 2208,
        refreshRate: Int = 90,
        bitrateKbps: Int = 150_000,
        codec: Codec = .h264,
        preferUSB: Bool = true
    ) {
        self.eyeWidth = eyeWidth
        self.eyeHeight = eyeHeight
        self.refreshRate = refreshRate
        self.bitrateKbps = bitrateKbps
        self.codec = codec
        self.preferUSB = preferUSB
    }

    public enum Codec: String, Sendable, CaseIterable {
        case h264 = "H.264"
        case hevc = "HEVC"
    }

    /// Total width for side-by-side stereo rendering.
    public var totalWidth: Int { eyeWidth * 2 }

    /// Convert to wire protocol ConfigPacket.
    public func toConfigPacket() -> ConfigPacket {
        ConfigPacket(
            width: UInt32(totalWidth),
            height: UInt32(eyeHeight),
            refreshRate: UInt32(refreshRate),
            codec: codec == .h264 ? 0 : 1,
            bitrateKbps: UInt32(bitrateKbps)
        )
    }

    /// Convert to encoder configuration.
    /// Automatically upgrades to HEVC if H.264 dimensions exceed hardware limits (4096px).
    public func toEncoderConfig() -> EncoderConfiguration {
        var encoderCodec: EncoderConfiguration.VideoCodec = codec == .h264 ? .h264 : .hevc

        // H.264 hardware encoder limit: 4096px on any dimension
        if encoderCodec == .h264 && (totalWidth > 4096 || eyeHeight > 4096) {
            encoderCodec = .hevc  // Auto-upgrade to HEVC for large resolutions
        }

        return EncoderConfiguration(
            width: totalWidth,
            height: eyeHeight,
            frameRate: refreshRate,
            bitrate: bitrateKbps * 1000,
            codec: encoderCodec,
            profile: .high,
            sliceMode: .perEye
        )
    }
}
