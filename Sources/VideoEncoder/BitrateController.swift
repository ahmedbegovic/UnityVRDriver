import Foundation
import os

/// Adaptive bitrate controller that adjusts encoding bitrate based on
/// network conditions and decoder feedback from the Quest.
public final class BitrateController: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "bitrate")

    private let minBitrate: Int
    private let maxBitrate: Int
    private var currentBitrate: Int
    private let lock = NSLock()

    // Sliding window of recent RTT and frame stats
    private var rttSamples: [TimeInterval] = []
    private var droppedFrameCount: Int = 0
    private var totalFrameCount: Int = 0

    public init(minBitrate: Int = 30_000_000,   // 30 Mbps floor
                maxBitrate: Int = 200_000_000,   // 200 Mbps ceiling
                initialBitrate: Int = 150_000_000) {
        self.minBitrate = minBitrate
        self.maxBitrate = maxBitrate
        self.currentBitrate = initialBitrate
    }

    public var bitrate: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentBitrate
    }

    /// Report a successfully received frame and its round-trip latency.
    public func reportFrameDelivered(rtt: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }

        rttSamples.append(rtt)
        if rttSamples.count > 60 { rttSamples.removeFirst() }
        totalFrameCount += 1
    }

    /// Report a dropped or late frame.
    public func reportFrameDropped() {
        lock.lock()
        defer { lock.unlock() }

        droppedFrameCount += 1
        totalFrameCount += 1
    }

    /// Recalculate the target bitrate. Call this periodically (e.g., once per second).
    public func update() -> Int {
        lock.lock()
        defer { lock.unlock() }

        guard totalFrameCount > 0 else { return currentBitrate }

        let dropRate = Double(droppedFrameCount) / Double(totalFrameCount)
        let avgRTT = rttSamples.isEmpty ? 0.0 : rttSamples.reduce(0, +) / Double(rttSamples.count)

        // Decrease bitrate if drop rate > 2% or average RTT > 15ms
        if dropRate > 0.02 || avgRTT > 0.015 {
            currentBitrate = max(minBitrate, currentBitrate * 85 / 100) // -15%
            logger.info("Bitrate decreased to \(self.currentBitrate / 1_000_000)Mbps (dropRate=\(dropRate, format: .fixed(precision: 3)), RTT=\(avgRTT * 1000, format: .fixed(precision: 1))ms)")
        }
        // Increase bitrate if conditions are good
        else if dropRate < 0.005 && avgRTT < 0.010 {
            currentBitrate = min(maxBitrate, currentBitrate * 105 / 100) // +5%
        }

        // Reset counters
        droppedFrameCount = 0
        totalFrameCount = 0

        return currentBitrate
    }
}
