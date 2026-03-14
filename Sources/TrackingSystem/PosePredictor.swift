import Foundation
import simd

/// Predicts future head pose using velocity extrapolation with
/// smoothing, jitter filtering, and confidence weighting.
///
/// Improvements over naive extrapolation:
/// - EMA (exponential moving average) smoothed velocities reduce jitter
/// - Outlier rejection discards implausible velocity spikes
/// - Confidence-weighted velocity favors high-quality samples
/// - Dynamic prediction horizon adapts to measured pipeline latency
public final class PosePredictor: @unchecked Sendable {
    private var ringBuffer: [HeadPose]
    private var writeIndex: Int = 0
    private var count: Int = 0
    private let capacity: Int
    private let lock: os_unfair_lock_t

    /// Default maximum prediction horizon (overridden by dynamic estimation).
    private static let defaultMaxPredictionSeconds: Float = 0.030 // 30ms

    /// Current max prediction horizon — can be updated dynamically.
    private var _maxPredictionSeconds: Float = defaultMaxPredictionSeconds

    /// EMA-smoothed linear velocity.
    private var smoothedLinearVelocity: SIMD3<Float> = .zero
    /// EMA-smoothed angular velocity.
    private var smoothedAngularVelocity: SIMD3<Float> = .zero

    /// EMA smoothing factor (0..1). Lower = more smoothing, higher = more responsive.
    /// 0.3 provides good balance between jitter reduction and tracking responsiveness.
    private let velocitySmoothingFactor: Float = 0.3

    /// Maximum plausible velocity in m/s. Samples exceeding this are rejected.
    /// 10 m/s catches most head-throw scenarios while filtering sensor glitches.
    private let maxLinearVelocity: Float = 10.0
    /// Maximum plausible angular velocity in rad/s (~1146 deg/s).
    private let maxAngularVelocity: Float = 20.0

    /// Variance of recent prediction errors (for confidence scoring).
    private var predictionVariance: Float = 0.0

    public init(capacity: Int = 10) {
        self.capacity = capacity
        self.ringBuffer = Array(repeating: .identity, count: capacity)
        self.lock = os_unfair_lock_t.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deallocate()
    }

    /// Update the maximum prediction horizon dynamically based on measured pipeline latency.
    /// Called by VRSession as latency estimates improve.
    public func updateMaxPrediction(seconds: Float) {
        withLock {
            // Clamp to sane range: 5ms – 50ms
            _maxPredictionSeconds = min(max(seconds, 0.005), 0.050)
        }
    }

    /// Current max prediction horizon in seconds.
    public var maxPredictionSeconds: Float {
        withLock { _maxPredictionSeconds }
    }

    /// Add a new tracking sample with jitter filtering and velocity smoothing.
    public func addSample(_ pose: HeadPose) {
        withLock {
            // Reject outlier velocities (sensor glitches)
            let linearSpeed = simd_length(pose.linearVelocity)
            let angularSpeed = simd_length(pose.angularVelocity)

            let useRawLinear = linearSpeed <= maxLinearVelocity
            let useRawAngular = angularSpeed <= maxAngularVelocity

            // Confidence-weighted EMA smoothing factor
            let alpha = velocitySmoothingFactor * pose.trackingConfidence

            if useRawLinear {
                smoothedLinearVelocity = simd_mix(
                    smoothedLinearVelocity,
                    pose.linearVelocity,
                    SIMD3(repeating: alpha)
                )
            }
            // If velocity is an outlier, keep the previous smoothed value

            if useRawAngular {
                smoothedAngularVelocity = simd_mix(
                    smoothedAngularVelocity,
                    pose.angularVelocity,
                    SIMD3(repeating: alpha)
                )
            }

            // Track prediction error variance for quality metrics
            if count > 0 {
                let prev = latestPose()
                let dtSamples = Float(pose.timestamp &- prev.timestamp) / 1_000_000_000.0
                if dtSamples > 0 && dtSamples < 0.1 {
                    let expectedPos = prev.position + smoothedLinearVelocity * dtSamples
                    let error = simd_length(pose.position - expectedPos)
                    predictionVariance = predictionVariance * 0.9 + error * error * 0.1
                }
            }

            ringBuffer[writeIndex] = pose
            writeIndex = (writeIndex + 1) % capacity
            if count < capacity { count += 1 }
        }
    }

    /// Predict the head pose at a future timestamp.
    ///
    /// Uses EMA-smoothed velocities and clamped prediction horizon.
    /// Position is extrapolated linearly; orientation uses angular velocity integration.
    public func predictedPose(at targetTime: UInt64) -> HeadPose {
        return withLock {
            guard count > 0 else { return .identity }

            let latest = latestPose()

            // Compute prediction delta, clamped to horizon
            let rawDt = Float(targetTime &- latest.localTimestamp) / 1_000_000_000.0
            let clampedDt = min(max(rawDt, 0), _maxPredictionSeconds)

            // Use smoothed velocities for prediction (reduced jitter)
            let predictedPosition = latest.position + smoothedLinearVelocity * clampedDt

            // Angular velocity extrapolation of orientation
            let angularDelta = smoothedAngularVelocity * clampedDt
            let angularMagnitude = simd_length(angularDelta)

            let predictedOrientation: simd_quatf
            if angularMagnitude > 1e-6 {
                let axis = angularDelta / angularMagnitude
                let deltaQuat = simd_quatf(angle: angularMagnitude, axis: axis)
                predictedOrientation = simd_normalize(deltaQuat * latest.orientation)
            } else {
                predictedOrientation = latest.orientation
            }

            return HeadPose(
                timestamp: latest.timestamp,
                localTimestamp: targetTime,
                position: predictedPosition,
                orientation: predictedOrientation,
                linearVelocity: smoothedLinearVelocity,
                angularVelocity: smoothedAngularVelocity,
                trackingConfidence: latest.trackingConfidence
            )
        }
    }

    /// Get the most recent pose without prediction.
    public func latestPose() -> HeadPose {
        guard count > 0 else { return .identity }
        let index = (writeIndex - 1 + capacity) % capacity
        return ringBuffer[index]
    }

    /// Current prediction error variance (mm²). Lower = more stable predictions.
    public var currentVariance: Float {
        withLock { predictionVariance }
    }

    // MARK: - Lock helpers

    private func withLock<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return body()
    }
}
