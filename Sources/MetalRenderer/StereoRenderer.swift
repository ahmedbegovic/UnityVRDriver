import Metal
import simd

/// Configuration for stereo VR rendering.
public struct StereoConfig: Sendable {
    public let eyeWidth: Int
    public let eyeHeight: Int
    public let refreshRate: Int
    public let ipd: Float  // Inter-pupillary distance in meters
    public let fovY: Float // Vertical field of view in radians

    public init(
        eyeWidth: Int = 2064,
        eyeHeight: Int = 2208,
        refreshRate: Int = 90,
        ipd: Float = 0.063,
        fovY: Float = Float.pi / 2.0
    ) {
        self.eyeWidth = eyeWidth
        self.eyeHeight = eyeHeight
        self.refreshRate = refreshRate
        self.ipd = ipd
        self.fovY = fovY
    }

    /// Total combined width (both eyes side by side).
    public var totalWidth: Int { eyeWidth * 2 }

    /// Frame interval in seconds.
    public var frameInterval: TimeInterval { 1.0 / TimeInterval(refreshRate) }

    /// Frame interval in nanoseconds.
    public var frameIntervalNanos: UInt64 { UInt64(1_000_000_000 / refreshRate) }

    /// Left eye offset from center (negative X).
    public var leftEyeOffset: SIMD3<Float> { SIMD3(-ipd / 2.0, 0, 0) }

    /// Right eye offset from center (positive X).
    public var rightEyeOffset: SIMD3<Float> { SIMD3(ipd / 2.0, 0, 0) }
}
