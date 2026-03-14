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
        eyeWidth: Int = 1440,
        eyeHeight: Int = 1584,
        refreshRate: Int = 72,
        bitrateKbps: Int = 60_000,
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

    /// Codec actually used on the wire after accounting for encoder limits.
    public var effectiveCodec: Codec {
        if codec == .h264 && (totalWidth > 4096 || eyeHeight > 4096) {
            return .hevc
        }
        return codec
    }

    /// Convert to wire protocol ConfigPacket.
    public func toConfigPacket() -> ConfigPacket {
        let selectedCodec = effectiveCodec
        return ConfigPacket(
            width: UInt32(totalWidth),
            height: UInt32(eyeHeight),
            refreshRate: UInt32(refreshRate),
            codec: selectedCodec == .h264 ? 0 : 1,
            bitrateKbps: UInt32(bitrateKbps)
        )
    }

    /// Convert to encoder configuration.
    /// Automatically upgrades to HEVC if H.264 dimensions exceed hardware limits (4096px).
    public func toEncoderConfig() -> EncoderConfiguration {
        let encoderCodec: EncoderConfiguration.VideoCodec = effectiveCodec == .h264 ? .h264 : .hevc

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
