import Foundation
import CoreMedia
import os
import QuestTransport

/// Manages the pipeline between VideoToolbox's encoder callback and the
/// TCP transport to the Quest. Runs all frame processing on a dedicated
/// GCD serial queue to avoid Swift async/await threading issues.
///
/// Responsibilities:
/// - IDR gating: drops P-frames until the first keyframe after connection
/// - Backpressure: blocks on synchronous TCP sends so frames queue naturally
/// - Reconnection: resets state when a new Quest connects
public final class FrameDispatcher: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "dispatcher")
    private let queue = DispatchQueue(label: "com.unitydriver.frame-dispatcher", qos: .userInteractive)

    private let encoder: VideoEncoderSession
    private let packetizer: FramePacketizer

    // Transport is set/cleared from the connection loop
    private var transport: TransportManager?
    private let transportLock = NSLock()

    // State — only accessed on `queue`
    private enum State { case waitingForIDR, streaming }
    private var state: State = .waitingForIDR
    private var frameCounter: UInt64 = 0

    // Backpressure — atomic pending count
    private let pendingCount = ManagedAtomic<Int32>(0)
    private static let maxPending: Int32 = 3

    public init(encoder: VideoEncoderSession, packetizer: FramePacketizer) {
        self.encoder = encoder
        self.packetizer = packetizer
    }

    // MARK: - Connection Lifecycle

    /// Called when a new Quest connection is established.
    public func setTransport(_ transport: TransportManager) {
        transportLock.lock()
        self.transport = transport
        transportLock.unlock()

        queue.async {
            self.state = .waitingForIDR
            self.frameCounter = 0
            self.encoder.forceIDR()
            self.logger.info("FrameDispatcher: reset for new connection, waiting for IDR")
        }
    }

    /// Called when the connection drops.
    public func clearTransport() {
        transportLock.lock()
        self.transport = nil
        transportLock.unlock()

        queue.async {
            self.state = .waitingForIDR
        }
    }

    /// Called when the Quest requests an IDR (e.g. decoder overflow).
    public func handleIDRRequest() {
        encoder.forceIDR()
        queue.async {
            self.state = .waitingForIDR
            self.logger.info("FrameDispatcher: IDR requested, gating until next keyframe")
        }
    }

    // MARK: - Frame Dispatch

    /// Called from VideoToolbox's encoder callback thread.
    /// Enqueues the frame for processing on the dispatcher's serial queue.
    /// Returns immediately — does not block the encoder thread.
    public func dispatch(sampleBuffer: CMSampleBuffer, poseTimestamp: UInt64) {
        // Quick check — don't even enqueue if no transport
        transportLock.lock()
        let hasTransport = transport != nil
        transportLock.unlock()
        guard hasTransport else { return }

        let isIDR = Self.isKeyframe(sampleBuffer)

        // Backpressure: if too many frames pending on the queue, drop non-IDR
        let pending = pendingCount.wrappingIncrementThenLoad(ordering: .relaxed)
        if pending > Self.maxPending && !isIDR {
            pendingCount.wrappingDecrementThenLoad(ordering: .relaxed)
            return
        }

        let retainedBuffer = sampleBuffer

        queue.async { [weak self] in
            guard let self else { return }
            defer { self.pendingCount.wrappingDecrementThenLoad(ordering: .relaxed) }

            // IDR gating
            switch self.state {
            case .waitingForIDR:
                guard isIDR else { return }
                self.state = .streaming
                self.logger.info("FrameDispatcher: got IDR, starting stream")

            case .streaming:
                break
            }

            self.transportLock.lock()
            guard let transport = self.transport else {
                self.transportLock.unlock()
                return
            }
            self.transportLock.unlock()

            self.frameCounter += 1
            if self.frameCounter <= 20 || self.frameCounter % 72 == 0 {
                NSLog("[FrameDispatcher] sending frame %llu (pending=%d)", self.frameCounter, self.pendingCount.load())
            }
            let packets = self.packetizer.packetize(
                sampleBuffer: retainedBuffer,
                frameIndex: self.frameCounter,
                poseTimestamp: poseTimestamp,
                sequenceBase: UInt32(self.frameCounter * 100)
            )

            for packet in packets {
                let wireData = packet.serialize()
                let ok = transport.sendPacketSync(
                    type: .videoFrame,
                    payload: wireData,
                    channel: .video,
                    priority: .normal
                )
                if !ok {
                    self.state = .waitingForIDR
                    self.encoder.forceIDR()
                    NSLog("[FrameDispatcher] send failed at frame %llu, requesting IDR", self.frameCounter)
                    break
                }
            }

            // Pace sends: sleep for roughly one frame interval so we don't
            // flood the TCP buffer faster than the decoder can process.
            // 72fps = ~13.9ms per frame
            Thread.sleep(forTimeInterval: 0.010) // 10ms
        }
    }

    // MARK: - Helpers

    private static func isKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true // No attachments = assume IDR
        }
        let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        return !notSync
    }
}

// Minimal atomic wrapper (avoid importing Atomics package)
final class ManagedAtomic<T: FixedWidthInteger>: @unchecked Sendable {
    private var _value: T
    private let lock = os_unfair_lock_t.allocate(capacity: 1)

    init(_ value: T) {
        _value = value
        lock.initialize(to: os_unfair_lock())
    }

    deinit { lock.deallocate() }

    enum Ordering { case relaxed }

    func load() -> T {
        os_unfair_lock_lock(lock)
        let result = _value
        os_unfair_lock_unlock(lock)
        return result
    }

    @discardableResult
    func wrappingIncrementThenLoad(ordering: Ordering) -> T {
        os_unfair_lock_lock(lock)
        _value &+= 1
        let result = _value
        os_unfair_lock_unlock(lock)
        return result
    }

    @discardableResult
    func wrappingDecrementThenLoad(ordering: Ordering) -> T {
        os_unfair_lock_lock(lock)
        _value &-= 1
        let result = _value
        os_unfair_lock_unlock(lock)
        return result
    }
}
