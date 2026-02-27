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
    public func toEncoderConfig() -> EncoderConfiguration {
        EncoderConfiguration(
            width: totalWidth,
            height: eyeHeight,
            frameRate: refreshRate,
            bitrate: bitrateKbps * 1000,
            codec: codec == .h264 ? .h264 : .hevc,
            profile: .high,
            sliceMode: .perEye
        )
    }
}
