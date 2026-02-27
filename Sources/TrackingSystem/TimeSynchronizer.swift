import Foundation

/// Synchronizes clocks between Quest and Mac using an NTP-like algorithm.
/// Computes offset so that: macTime = questTime - offset
public final class TimeSynchronizer: @unchecked Sendable {
    private var offset: Int64 = 0
    private var rtt: UInt64 = 0
    private var samples: [(offset: Int64, rtt: UInt64)] = []
    private let lock = NSLock()
    private let maxSamples = 10

    public init() {}

    /// Process a round-trip time sync measurement.
    public func processSyncReply(t1: UInt64, t2: UInt64, t3: UInt64, t4: UInt64) {
        lock.lock()
        defer { lock.unlock() }

        let measuredRTT = (t4 - t1) - (t3 - t2)
        let measuredOffset = Int64((t2 + t3)) / 2 - Int64((t1 + t4)) / 2

        samples.append((offset: measuredOffset, rtt: measuredRTT))
        if samples.count > maxSamples {
            samples.removeFirst()
        }

        // Use median filtering — select the sample with median RTT
        let sorted = samples.sorted { $0.rtt < $1.rtt }
        let median = sorted[sorted.count / 2]

        self.offset = median.offset
        self.rtt = median.rtt
    }

    /// Convert a Quest timestamp to Mac monotonic time.
    public func toLocalTime(_ questTimestamp: UInt64) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return UInt64(Int64(questTimestamp) - offset)
    }

    /// Current estimated round-trip time in nanoseconds.
    public var currentRTT: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return rtt
    }

    /// Current clock offset in nanoseconds.
    public var currentOffset: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return offset
    }
}
