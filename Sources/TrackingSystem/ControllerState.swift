import simd
import Foundation

public struct ControllerButtons: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let a           = ControllerButtons(rawValue: 1 << 0)
    public static let b           = ControllerButtons(rawValue: 1 << 1)
    public static let x           = ControllerButtons(rawValue: 1 << 2)
    public static let y           = ControllerButtons(rawValue: 1 << 3)
    public static let menu        = ControllerButtons(rawValue: 1 << 4)
    public static let thumbstickL = ControllerButtons(rawValue: 1 << 5)
    public static let thumbstickR = ControllerButtons(rawValue: 1 << 6)
    public static let triggerL    = ControllerButtons(rawValue: 1 << 7)
    public static let triggerR    = ControllerButtons(rawValue: 1 << 8)
    public static let gripL       = ControllerButtons(rawValue: 1 << 9)
    public static let gripR       = ControllerButtons(rawValue: 1 << 10)
}

public struct HapticPulse: Sendable {
    public let duration: Float
    public let frequency: Float
    public let amplitude: Float

    public init(duration: Float, frequency: Float, amplitude: Float) {
        self.duration = duration
        self.frequency = frequency
        self.amplitude = amplitude
    }
}

public struct ControllerState: Sendable {
    public let timestamp: UInt64
    public let hand: Hand
    public let position: SIMD3<Float>
    public let orientation: simd_quatf
    public let linearVelocity: SIMD3<Float>
    public let angularVelocity: SIMD3<Float>
    public let isTracked: Bool

    public let buttons: ControllerButtons
    public let touches: ControllerButtons

    public let triggerValue: Float
    public let gripValue: Float
    public let thumbstick: SIMD2<Float>

    public var hapticPulse: HapticPulse?

    public enum Hand: UInt8, Sendable {
        case left = 0
        case right = 1
    }
}

// MARK: - Serialization

extension ControllerState {
    /// Byte layout: timestamp(8) + hand(1) + isTracked(1) + padding(2) +
    /// position(12) + orientation(16) + linearVelocity(12) + angularVelocity(12) +
    /// buttons(4) + touches(4) + trigger(4) + grip(4) + thumbstick(8) = 88 bytes
    public static let serializedSize = 88

    public static func deserialize(from data: Data) -> ControllerState {
        precondition(data.count >= serializedSize)
        return data.withUnsafeBytes { buf in
            var offset = 0
            func read<T>(_ type: T.Type) -> T {
                let value = buf.loadUnaligned(fromByteOffset: offset, as: T.self)
                offset += MemoryLayout<T>.size
                return value
            }

            let timestamp = read(UInt64.self)
            let handRaw = read(UInt8.self)
            let isTrackedRaw = read(UInt8.self)
            offset += 2 // padding
            let px = read(Float.self), py = read(Float.self), pz = read(Float.self)
            let qx = read(Float.self), qy = read(Float.self), qz = read(Float.self), qw = read(Float.self)
            let lvx = read(Float.self), lvy = read(Float.self), lvz = read(Float.self)
            let avx = read(Float.self), avy = read(Float.self), avz = read(Float.self)
            let buttons = read(UInt32.self)
            let touches = read(UInt32.self)
            let trigger = read(Float.self)
            let grip = read(Float.self)
            let tsx = read(Float.self), tsy = read(Float.self)

            return ControllerState(
                timestamp: timestamp,
                hand: Hand(rawValue: handRaw) ?? .left,
                position: SIMD3(px, py, pz),
                orientation: simd_quatf(ix: qx, iy: qy, iz: qz, r: qw),
                linearVelocity: SIMD3(lvx, lvy, lvz),
                angularVelocity: SIMD3(avx, avy, avz),
                isTracked: isTrackedRaw != 0,
                buttons: ControllerButtons(rawValue: buttons),
                touches: ControllerButtons(rawValue: touches),
                triggerValue: trigger,
                gripValue: grip,
                thumbstick: SIMD2(tsx, tsy)
            )
        }
    }
}
