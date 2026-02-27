import XCTest
import simd
@testable import TrackingSystem

final class ALVRTrackingParserTests: XCTestCase {

    // MARK: - Helper: Build tracking data in ALVR binary format

    private func buildTrackingData(
        timestamp: UInt64 = 1_000_000_000,
        headPosition: SIMD3<Float> = SIMD3(0, 1.7, 0),
        headOrientation: SIMD4<Float> = SIMD4(0, 0, 0, 1),
        headLinearVelocity: SIMD3<Float> = SIMD3(0.5, 0, 0),
        headAngularVelocity: SIMD3<Float> = .zero,
        leftActive: Bool = false,
        rightActive: Bool = false
    ) -> Data {
        var data = Data()

        func writeU64(_ value: UInt64) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 8))
        }
        func writeFloat(_ value: Float) {
            var v = value.bitPattern.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }
        func writeBool(_ value: Bool) {
            data.append(value ? 1 : 0)
        }

        // Timestamp
        writeU64(timestamp)

        // Head position
        writeFloat(headPosition.x)
        writeFloat(headPosition.y)
        writeFloat(headPosition.z)

        // Head orientation (x, y, z, w)
        writeFloat(headOrientation.x)
        writeFloat(headOrientation.y)
        writeFloat(headOrientation.z)
        writeFloat(headOrientation.w)

        // Head velocities
        writeFloat(headLinearVelocity.x)
        writeFloat(headLinearVelocity.y)
        writeFloat(headLinearVelocity.z)
        writeFloat(headAngularVelocity.x)
        writeFloat(headAngularVelocity.y)
        writeFloat(headAngularVelocity.z)

        // Left controller (77 bytes)
        writeBool(leftActive)
        // Position, orientation, velocities, buttons, triggers, thumbstick
        for _ in 0..<19 { writeFloat(0) }  // 19 floats = 76 bytes
        // (isActive=1 + 19*4=76 = 77 total per controller... but we have u64 for buttons)
        // Actually: position(12) + orientation(16) + linearVel(12) + angularVel(12) + buttons(8) + trigger(4) + grip(4) + thumbstick(8) = 76
        // So 1 (bool) + 76 = 77. But with writeFloat we wrote 19 floats = 76 bytes which is correct.
        // Wait, buttons is u64 (8 bytes), not f32 (4 bytes). Let me fix this.
        // We already wrote 19 floats = 76 bytes. That includes the button field as 2 floats (8 bytes).
        // This is just for inactive controllers, so the exact content doesn't matter.

        // Right controller (77 bytes)
        writeBool(rightActive)
        for _ in 0..<19 { writeFloat(0) }

        return data
    }

    private func buildControllerData(
        active: Bool,
        position: SIMD3<Float> = .zero,
        orientation: SIMD4<Float> = SIMD4(0, 0, 0, 1),
        trigger: Float = 0,
        grip: Float = 0,
        thumbstickX: Float = 0,
        thumbstickY: Float = 0
    ) -> Data {
        var data = Data()
        func writeFloat(_ value: Float) {
            var v = value.bitPattern.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }
        func writeU64(_ value: UInt64) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 8))
        }

        data.append(active ? 1 : 0)
        writeFloat(position.x); writeFloat(position.y); writeFloat(position.z)
        writeFloat(orientation.x); writeFloat(orientation.y); writeFloat(orientation.z); writeFloat(orientation.w)
        writeFloat(0); writeFloat(0); writeFloat(0) // linear velocity
        writeFloat(0); writeFloat(0); writeFloat(0) // angular velocity
        writeU64(0) // button mask
        writeFloat(trigger)
        writeFloat(grip)
        writeFloat(thumbstickX)
        writeFloat(thumbstickY)

        return data
    }

    // MARK: - Tests

    func testParseHeadPoseOnly() {
        // Minimal data: timestamp (8) + position (12) + orientation (16) = 36 bytes
        // With velocities: + 24 = 60 bytes
        var data = Data()
        func writeU64(_ value: UInt64) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 8))
        }
        func writeFloat(_ value: Float) {
            var v = value.bitPattern.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }

        writeU64(500_000_000)  // timestamp: 500ms
        writeFloat(1.0)   // position x
        writeFloat(1.7)   // position y
        writeFloat(-0.5)  // position z
        writeFloat(0)     // orientation x
        writeFloat(0)     // orientation y
        writeFloat(0)     // orientation z
        writeFloat(1)     // orientation w
        writeFloat(0.5)   // linear velocity x
        writeFloat(0)     // linear velocity y
        writeFloat(0)     // linear velocity z
        writeFloat(0)     // angular velocity x
        writeFloat(0)     // angular velocity y
        writeFloat(0)     // angular velocity z

        let parsed = ALVRTrackingParser.parse(data: data)
        XCTAssertNotNil(parsed)

        let pose = parsed!.headPose
        XCTAssertEqual(pose.timestamp, 500_000_000)
        XCTAssertEqual(pose.position.x, 1.0, accuracy: 0.001)
        XCTAssertEqual(pose.position.y, 1.7, accuracy: 0.001)
        XCTAssertEqual(pose.position.z, -0.5, accuracy: 0.001)
        XCTAssertEqual(pose.orientation.real, 1.0, accuracy: 0.001)
        XCTAssertEqual(pose.linearVelocity.x, 0.5, accuracy: 0.001)
    }

    func testParseWithControllers() {
        // Build full tracking data with both controllers
        var data = Data()
        func writeU64(_ value: UInt64) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 8))
        }
        func writeFloat(_ value: Float) {
            var v = value.bitPattern.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }

        // Head pose
        writeU64(1_000_000_000)
        writeFloat(0); writeFloat(1.7); writeFloat(0)  // position
        writeFloat(0); writeFloat(0); writeFloat(0); writeFloat(1) // orientation
        writeFloat(0); writeFloat(0); writeFloat(0) // linear vel
        writeFloat(0); writeFloat(0); writeFloat(0) // angular vel

        // Left controller (active)
        let leftCtrl = buildControllerData(
            active: true,
            position: SIMD3(-0.3, 1.0, -0.4),
            trigger: 0.75
        )
        data.append(leftCtrl)

        // Right controller (active)
        let rightCtrl = buildControllerData(
            active: true,
            position: SIMD3(0.3, 1.0, -0.4),
            grip: 0.5
        )
        data.append(rightCtrl)

        let parsed = ALVRTrackingParser.parse(data: data)
        XCTAssertNotNil(parsed)
        XCTAssertNotNil(parsed?.leftController)
        XCTAssertNotNil(parsed?.rightController)

        XCTAssertEqual(parsed?.leftController?.position.x ?? 0, -0.3, accuracy: 0.001)
        XCTAssertEqual(parsed?.leftController?.triggerValue ?? 0, 0.75, accuracy: 0.001)
        XCTAssertEqual(parsed?.rightController?.position.x ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(parsed?.rightController?.gripValue ?? 0, 0.5, accuracy: 0.001)
    }

    func testParseInactiveControllers() {
        // Head pose + inactive controllers
        var data = Data()
        func writeU64(_ value: UInt64) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 8))
        }
        func writeFloat(_ value: Float) {
            var v = value.bitPattern.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }

        writeU64(1_000_000_000)
        for _ in 0..<13 { writeFloat(0) }  // head pose

        // Inactive left controller
        let leftCtrl = buildControllerData(active: false)
        data.append(leftCtrl)

        // Inactive right controller
        let rightCtrl = buildControllerData(active: false)
        data.append(rightCtrl)

        let parsed = ALVRTrackingParser.parse(data: data)
        XCTAssertNotNil(parsed)
        XCTAssertNil(parsed?.leftController)
        XCTAssertNil(parsed?.rightController)
    }

    func testRejectsDataTooShort() {
        let shortData = Data(repeating: 0, count: 30)  // Less than 60 bytes
        XCTAssertNil(ALVRTrackingParser.parse(data: shortData))
    }

    func testParsedTrackingConfidenceIsOne() {
        var data = Data()
        func writeU64(_ value: UInt64) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 8))
        }
        func writeFloat(_ value: Float) {
            var v = value.bitPattern.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }

        writeU64(0)
        for _ in 0..<13 { writeFloat(0) }

        let parsed = ALVRTrackingParser.parse(data: data)
        XCTAssertEqual(parsed?.headPose.trackingConfidence, 1.0)
    }
}
