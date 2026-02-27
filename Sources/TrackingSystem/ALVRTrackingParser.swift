import Foundation
import simd

/// Parses ALVR-format tracking data from the Quest client into
/// HeadPose and ControllerState structs used by the rest of the pipeline.
///
/// ALVR sends tracking as a single packet containing head pose + both controllers.
/// The binary format uses bincode serialization (little-endian, sequential fields).
///
/// Self-contained parser — no dependency on QuestTransport module.
public enum ALVRTrackingParser {

    /// Parse an ALVR tracking packet into a HeadPose and optional controller states.
    ///
    /// ALVR tracking binary format:
    /// - targetTimestampNs: u64 (8 bytes)
    /// - head position: 3x f32 (12 bytes)
    /// - head orientation: 4x f32 quaternion xyzw (16 bytes)
    /// - head linear velocity: 3x f32 (12 bytes)
    /// - head angular velocity: 3x f32 (12 bytes)
    /// - left controller data (77 bytes)
    /// - right controller data (77 bytes)
    ///
    /// Minimum size: 60 bytes (timestamp + position + orientation).
    /// Full size with velocities: 84 bytes.
    /// Full size with both controllers: ~238 bytes.
    public static func parse(data: Data) -> ParsedTracking? {
        guard data.count >= 60 else { return nil }

        return data.withUnsafeBytes { buf in
            var offset = 0

            func read<T>(_ type: T.Type) -> T? {
                guard offset + MemoryLayout<T>.size <= buf.count else { return nil }
                let value = buf.loadUnaligned(fromByteOffset: offset, as: T.self)
                offset += MemoryLayout<T>.size
                return value
            }

            func readFloat() -> Float { read(Float.self) ?? 0 }

            // Target timestamp (nanoseconds)
            guard let timestamp = read(UInt64.self) else { return nil }

            // Head position
            let hpx = readFloat(), hpy = readFloat(), hpz = readFloat()
            // Head orientation (quaternion: x, y, z, w)
            let hox = readFloat(), hoy = readFloat(), hoz = readFloat(), how = readFloat()

            guard offset <= buf.count else { return nil }

            // Head velocities (if available)
            var hlvx: Float = 0, hlvy: Float = 0, hlvz: Float = 0
            var havx: Float = 0, havy: Float = 0, havz: Float = 0

            if offset + 24 <= buf.count {  // 6 floats = 24 bytes
                hlvx = readFloat(); hlvy = readFloat(); hlvz = readFloat()
                havx = readFloat(); havy = readFloat(); havz = readFloat()
            }

            let headPose = HeadPose(
                timestamp: timestamp,
                localTimestamp: 0,  // Set by TimeSynchronizer later
                position: SIMD3(hpx, hpy, hpz),
                orientation: simd_quatf(ix: hox, iy: hoy, iz: hoz, r: how),
                linearVelocity: SIMD3(hlvx, hlvy, hlvz),
                angularVelocity: SIMD3(havx, havy, havz),
                trackingConfidence: 1.0
            )

            // Parse controllers if data remains
            let leftController = parseController(buf: buf, offset: &offset, hand: .left, timestamp: timestamp)
            let rightController = parseController(buf: buf, offset: &offset, hand: .right, timestamp: timestamp)

            return ParsedTracking(
                headPose: headPose,
                leftController: leftController,
                rightController: rightController
            )
        }
    }

    /// Parse a single controller's data from the buffer.
    ///
    /// Controller format:
    /// - isActive: u8 (1 byte)
    /// - position: 3x f32 (12 bytes)
    /// - orientation: 4x f32 quat xyzw (16 bytes)
    /// - linear velocity: 3x f32 (12 bytes)
    /// - angular velocity: 3x f32 (12 bytes)
    /// - button mask: u64 (8 bytes)
    /// - trigger value: f32 (4 bytes)
    /// - grip value: f32 (4 bytes)
    /// - thumbstick x: f32 (4 bytes)
    /// - thumbstick y: f32 (4 bytes)
    ///
    /// Total: 77 bytes per controller.
    private static func parseController(
        buf: UnsafeRawBufferPointer,
        offset: inout Int,
        hand: ControllerState.Hand,
        timestamp: UInt64
    ) -> ControllerState? {
        // Need at least 77 bytes for a controller
        guard offset + 77 <= buf.count else { return nil }

        func read<T>(_ type: T.Type) -> T {
            let value = buf.loadUnaligned(fromByteOffset: offset, as: T.self)
            offset += MemoryLayout<T>.size
            return value
        }

        let isActive: UInt8 = read(UInt8.self)
        guard isActive != 0 else {
            // Skip inactive controller data
            offset += 76  // 77 - 1 (already read isActive)
            return nil
        }

        let px = read(Float.self), py = read(Float.self), pz = read(Float.self)
        let ox = read(Float.self), oy = read(Float.self), oz = read(Float.self), ow = read(Float.self)
        let lvx = read(Float.self), lvy = read(Float.self), lvz = read(Float.self)
        let avx = read(Float.self), avy = read(Float.self), avz = read(Float.self)
        let buttonMask = read(UInt64.self)
        let trigger = read(Float.self)
        let grip = read(Float.self)
        let tsx = read(Float.self)
        let tsy = read(Float.self)

        return ControllerState(
            timestamp: timestamp,
            hand: hand,
            position: SIMD3(px, py, pz),
            orientation: simd_quatf(ix: ox, iy: oy, iz: oz, r: ow),
            linearVelocity: SIMD3(lvx, lvy, lvz),
            angularVelocity: SIMD3(avx, avy, avz),
            isTracked: true,
            buttons: ControllerButtons(rawValue: UInt32(buttonMask & 0xFFFF_FFFF)),
            touches: ControllerButtons(rawValue: 0),
            triggerValue: trigger,
            gripValue: grip,
            thumbstick: SIMD2(tsx, tsy)
        )
    }
}

// MARK: - Parsed Result

/// Container for parsed tracking data from a single ALVR tracking packet.
public struct ParsedTracking: Sendable {
    public let headPose: HeadPose
    public let leftController: ControllerState?
    public let rightController: ControllerState?
}
