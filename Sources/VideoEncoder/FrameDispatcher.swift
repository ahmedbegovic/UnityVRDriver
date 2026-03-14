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
/// - Credit-based backpressure: only sends when Quest reports available credits
/// - Completion-driven sends: no Thread.sleep, no DispatchSemaphore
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

    // Credit-based backpressure — only accessed on `queue`
    // credits tracks how many more frames we're allowed to send.
    // Each send decrements credits; each Quest ack replenishes them.
    private var credits: Int = 3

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
            self.credits = 3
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

    /// Called when the Quest sends a frame acknowledgment with credits.
    public func receiveFrameAck(lastRenderedFrame: UInt64, availableCredits: UInt8) {
        queue.async {
            self.credits = Int(availableCredits)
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
        let retainedBuffer = sampleBuffer

        queue.async { [weak self] in
            guard let self else { return }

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
                self.logger.info("frame \(self.frameCounter) (credits=\(self.credits))")
            }

            if self.credits <= 0 && !isIDR {
                // No credits — drop P-frame and request IDR for recovery
                self.state = .waitingForIDR
                self.encoder.forceIDR()
                NSLog("[FrameDispatcher] no credits, dropping P-frame %llu, requesting IDR",
                      self.frameCounter)
                return
            }

            let videoPackets = self.packetizer.packetize(
                sampleBuffer: retainedBuffer,
                frameIndex: self.frameCounter,
                poseTimestamp: poseTimestamp,
                sequenceBase: UInt32(self.frameCounter * 100)
            )

            // Build wire-ready packets (header + payload) for each fragment
            let wirePackets = videoPackets.map { packet in
                transport.buildPacket(type: .videoFrame, payload: packet.serialize())
            }

            // Spend a credit and send immediately. Multiple frames can be
            // in-flight concurrently — TCP handles ordering, and the Quest
            // decoder input queue (capacity 10) absorbs bursts.
            self.credits -= 1

            self.sendPacketsChained(wirePackets, transport: transport) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.queue.async {
                        self.state = .waitingForIDR
                        self.encoder.forceIDR()
                        NSLog("[FrameDispatcher] send failed at frame %llu: %@, requesting IDR",
                              self.frameCounter, error.localizedDescription)
                    }
                }
            }
        }
    }

    // MARK: - Send Pipeline

    /// Send an array of wire-ready packets sequentially via completion chaining.
    /// Each packet waits for the previous send's completion before proceeding.
    /// TCP backpressure is applied naturally: if the kernel buffer is full,
    /// the completion handler is delayed until space is available.
    private func sendPacketsChained(_ packets: [Data], transport: TransportManager,
                                    completion: @escaping (Error?) -> Void) {
        var index = 0

        func sendNext() {
            guard index < packets.count else {
                completion(nil)
                return
            }
            let data = packets[index]
            index += 1
            transport.sendDirect(data) { error in
                if let error {
                    completion(error)
                } else {
                    sendNext()
                }
            }
        }

        sendNext()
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
