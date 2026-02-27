import simd
import Foundation

/// Represents the head-mounted display's position and orientation in 3D space.
/// All values are in the Quest's tracking coordinate system (right-handed, Y-up).
public struct HeadPose: Sendable {
    public let timestamp: UInt64
    public var localTimestamp: UInt64
    public let position: SIMD3<Float>
    public let orientation: simd_quatf
    public let linearVelocity: SIMD3<Float>
    public let angularVelocity: SIMD3<Float>
    public let trackingConfidence: Float

    public static let identity = HeadPose(
        timestamp: 0,
        localTimestamp: 0,
        position: .zero,
        orientation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
        linearVelocity: .zero,
        angularVelocity: .zero,
        trackingConfidence: 0
    )

    public var viewMatrix: simd_float4x4 {
        let rotation = simd_float3x3(orientation)
        let invRotation = rotation.transpose
        let invTranslation = -(invRotation * position)

        return simd_float4x4(rows: [
            SIMD4(invRotation.columns.0, invTranslation.x),
            SIMD4(invRotation.columns.1, invTranslation.y),
            SIMD4(invRotation.columns.2, invTranslation.z),
            SIMD4(0, 0, 0, 1),
        ])
    }
}

// MARK: - Serialization

extension HeadPose {
    /// Byte layout: timestamp(8) + localTimestamp(8) + position(12) + orientation(16) +
    /// linearVelocity(12) + angularVelocity(12) + confidence(4) = 72 bytes
    public static let serializedSize = 72

    public static func deserialize(from data: Data) -> HeadPose {
        precondition(data.count >= serializedSize)
        return data.withUnsafeBytes { buf in
            var offset = 0
            func read<T>(_ type: T.Type) -> T {
                let value = buf.loadUnaligned(fromByteOffset: offset, as: T.self)
                offset += MemoryLayout<T>.size
                return value
            }

            let timestamp = read(UInt64.self)
            let localTimestamp = read(UInt64.self)
            let px = read(Float.self), py = read(Float.self), pz = read(Float.self)
            let qx = read(Float.self), qy = read(Float.self), qz = read(Float.self), qw = read(Float.self)
            let lvx = read(Float.self), lvy = read(Float.self), lvz = read(Float.self)
            let avx = read(Float.self), avy = read(Float.self), avz = read(Float.self)
            let confidence = read(Float.self)

            return HeadPose(
                timestamp: timestamp,
                localTimestamp: localTimestamp,
                position: SIMD3(px, py, pz),
                orientation: simd_quatf(ix: qx, iy: qy, iz: qz, r: qw),
                linearVelocity: SIMD3(lvx, lvy, lvz),
                angularVelocity: SIMD3(avx, avy, avz),
                trackingConfidence: confidence
            )
        }
    }

    public func serialize() -> Data {
        var data = Data(capacity: Self.serializedSize)
        withUnsafeBytes(of: timestamp) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: localTimestamp) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: position.x) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: position.y) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: position.z) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: orientation.imag.x) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: orientation.imag.y) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: orientation.imag.z) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: orientation.real) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: linearVelocity.x) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: linearVelocity.y) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: linearVelocity.z) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: angularVelocity.x) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: angularVelocity.y) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: angularVelocity.z) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: trackingConfidence) { data.append(contentsOf: $0) }
        return data
    }
}
