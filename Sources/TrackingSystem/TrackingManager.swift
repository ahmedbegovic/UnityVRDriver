import Foundation
import os

/// Central tracking state manager. Processes incoming tracking packets
/// from the Quest and provides predicted poses for the renderer.
public final class TrackingManager: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "tracking")
    /// Exposed for VRSession to update prediction horizon dynamically (Phase 3).
    public let posePredictor = PosePredictor()
    private let timeSynchronizer = TimeSynchronizer()

    private var latestHeadPose: HeadPose = .identity
    private var leftController: ControllerState?
    private var rightController: ControllerState?
    private let lock: os_unfair_lock_t

    public init() {
        lock = os_unfair_lock_t.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deallocate()
    }

    // MARK: - Packet Processing

    /// Process a raw tracking packet received from transport.
    public func processTrackingData(_ data: Data, packetType: UInt16) {
        switch packetType {
        case 0x0200: // headPose
            guard data.count >= HeadPose.serializedSize else {
                logger.warning("Head pose packet too small: \(data.count)")
                return
            }
            var pose = HeadPose.deserialize(from: data)
            pose.localTimestamp = timeSynchronizer.toLocalTime(pose.timestamp)
            posePredictor.addSample(pose)
            withLock { latestHeadPose = pose }

        case 0x0201: // controllerState
            guard data.count >= ControllerState.serializedSize else {
                logger.warning("Controller packet too small: \(data.count)")
                return
            }
            let state = ControllerState.deserialize(from: data)
            withLock {
                if state.hand == .left { leftController = state }
                else { rightController = state }
            }

        case 0x0401: // timeSyncReply
            guard data.count >= 32 else { return }
            data.withUnsafeBytes { buf in
                let t1 = buf.loadUnaligned(fromByteOffset: 0, as: UInt64.self).littleEndian
                let t2 = buf.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian
                let t3 = buf.loadUnaligned(fromByteOffset: 16, as: UInt64.self).littleEndian
                let t4 = buf.loadUnaligned(fromByteOffset: 24, as: UInt64.self).littleEndian
                timeSynchronizer.processSyncReply(t1: t1, t2: t2, t3: t3, t4: t4)
            }

        default:
            logger.debug("Unhandled tracking packet type: 0x\(String(packetType, radix: 16))")
        }
    }

    // MARK: - Direct Updates (ALVR path)

    /// Directly update the head pose (used by ALVR tracking parser).
    public func updateHeadPose(_ pose: HeadPose) {
        posePredictor.addSample(pose)
        withLock { latestHeadPose = pose }
    }

    /// Directly update a controller state (used by ALVR tracking parser).
    public func updateControllerState(_ state: ControllerState) {
        withLock {
            if state.hand == .left { leftController = state }
            else { rightController = state }
        }
    }

    // MARK: - Pose Queries

    /// Get the predicted head pose for the given display time.
    /// Called by the renderer at the start of each frame.
    public func predictedPose(displayTime: UInt64) -> HeadPose {
        posePredictor.predictedPose(at: displayTime)
    }

    /// Get the latest raw (unpredicted) head pose.
    public var currentHeadPose: HeadPose {
        withLock { latestHeadPose }
    }

    /// Get the latest controller states.
    public var controllers: (left: ControllerState?, right: ControllerState?) {
        withLock { (leftController, rightController) }
    }

    /// Access the time synchronizer for sending sync packets.
    public var timeSync: TimeSynchronizer { timeSynchronizer }

    // MARK: - Lock Helper

    private func withLock<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return body()
    }
}
