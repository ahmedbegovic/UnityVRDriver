import XCTest
import simd
@testable import TrackingSystem

final class PosePredictorTests: XCTestCase {

    func testPredictedPoseExtrapolatesPosition() {
        let predictor = PosePredictor()

        let pose = HeadPose(
            timestamp: 1_000_000_000,    // 1 second in nanoseconds
            localTimestamp: 1_000_000_000,
            position: SIMD3(0, 1.5, 0),   // Standing height
            orientation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
            linearVelocity: SIMD3(1, 0, 0),  // Moving right at 1 m/s
            angularVelocity: .zero,
            trackingConfidence: 1.0
        )

        predictor.addSample(pose)

        // Predict 10ms into the future
        let targetTime: UInt64 = 1_010_000_000 // +10ms
        let predicted = predictor.predictedPose(at: targetTime)

        // Position should extrapolate: 0 + 1.0 * 0.010 = 0.010
        XCTAssertEqual(predicted.position.x, 0.01, accuracy: 0.001)
        XCTAssertEqual(predicted.position.y, 1.5, accuracy: 0.001)
        XCTAssertEqual(predicted.position.z, 0, accuracy: 0.001)
    }

    func testPredictionClampedToMaxHorizon() {
        let predictor = PosePredictor()

        let pose = HeadPose(
            timestamp: 1_000_000_000,
            localTimestamp: 1_000_000_000,
            position: .zero,
            orientation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
            linearVelocity: SIMD3(1, 0, 0),
            angularVelocity: .zero,
            trackingConfidence: 1.0
        )

        predictor.addSample(pose)

        // Predict 100ms into the future (should be clamped to 30ms)
        let targetTime: UInt64 = 1_100_000_000
        let predicted = predictor.predictedPose(at: targetTime)

        // Clamped to 30ms: 1.0 * 0.030 = 0.030
        XCTAssertEqual(predicted.position.x, 0.03, accuracy: 0.001)
    }

    func testIdentityReturnedWhenNoSamples() {
        let predictor = PosePredictor()
        let predicted = predictor.predictedPose(at: 1_000_000_000)
        XCTAssertEqual(predicted.position, .zero)
    }
}
