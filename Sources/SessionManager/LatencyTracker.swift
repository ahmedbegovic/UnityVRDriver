import Foundation
import os

/// Tracks end-to-end latency through every stage of the VR pipeline.
///
/// Phase 3 improvements:
/// - Percentile calculations (p50, p95, p99) for latency
/// - Dynamic pipeline latency estimation for pose prediction
/// - GPU execution time tracking (from Metal completion handlers)
/// - Jitter statistics for spike detection
public final class LatencyTracker: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.unitydriver", category: "latency")
    private let lock = NSLock()

    // Per-frame timing data
    private var frameTimings: [UInt64: FrameTiming] = [:]
    private var completedTimings: [FrameTiming] = []
    private let maxHistory = 120

    // Cached timebase info (avoid repeated syscall)
    private let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    // Dynamic pipeline latency estimation (EMA-smoothed)
    private var _estimatedPipelineLatencyNanos: UInt64 = 15_000_000 // 15ms initial
    private let pipelineLatencySmoothingFactor: Double = 0.1

    public init() {}

    // MARK: - Recording

    /// Record when a frame starts rendering.
    public func recordRenderStart(frameIndex: UInt64) {
        lock.withLock {
            frameTimings[frameIndex] = FrameTiming(
                frameIndex: frameIndex,
                renderStart: mach_absolute_time(),
                timebaseInfo: timebaseInfo
            )
        }
    }

    /// Record when a frame finishes rendering (GPU submitted, not necessarily complete).
    public func recordRenderEnd(frameIndex: UInt64) {
        lock.withLock {
            frameTimings[frameIndex]?.renderEnd = mach_absolute_time()
        }
    }

    /// Record GPU execution time (from Metal completion handler).
    public func recordGPUTime(frameIndex: UInt64, gpuNanos: UInt64) {
        lock.withLock {
            frameTimings[frameIndex]?.gpuTimeNanos = gpuNanos
        }
    }

    /// Record when encoding completes.
    public func recordEncodeEnd(frameIndex: UInt64) {
        lock.withLock {
            var timing = frameTimings[frameIndex]
            timing?.encodeEnd = mach_absolute_time()
            if let t = timing { frameTimings[frameIndex] = t }

            // Update pipeline latency estimate after encode (render→encode is the Mac-side pipeline)
            if let t = timing, t.renderStart > 0, t.encodeEnd > t.renderStart {
                let pipelineNs = machToNanos(t.encodeEnd - t.renderStart)
                updatePipelineEstimate(pipelineNs)
            }
        }
    }

    /// Record when the frame is sent over the transport.
    public func recordSendTime(frameIndex: UInt64) {
        lock.withLock {
            frameTimings[frameIndex]?.sendTime = mach_absolute_time()

            // Auto-complete if we don't expect display confirmation
            if var timing = frameTimings.removeValue(forKey: frameIndex) {
                timing.sendTime = mach_absolute_time()
                completedTimings.append(timing)
                if completedTimings.count > maxHistory {
                    completedTimings.removeFirst()
                }
            }
        }
    }

    /// Record when the Quest reports it decoded/displayed the frame.
    public func recordDisplayConfirmation(frameIndex: UInt64, questDisplayTime: UInt64) {
        lock.withLock {
            guard var timing = frameTimings.removeValue(forKey: frameIndex) else { return }
            timing.displayConfirmed = mach_absolute_time()
            timing.questDisplayTime = questDisplayTime

            completedTimings.append(timing)
            if completedTimings.count > maxHistory {
                completedTimings.removeFirst()
            }
        }
    }

    // MARK: - Queries

    /// Get average latencies over recent frames.
    public var averageLatencies: LatencySummary {
        lock.withLock { computeSummary() }
    }

    /// Get detailed latency statistics with percentiles.
    public var detailedStats: LatencyStats {
        lock.withLock { computeDetailedStats() }
    }

    /// Estimated pipeline latency in nanoseconds.
    /// Updated dynamically based on measured render→encode time.
    /// Used by PosePredictor and VRSession for prediction horizon.
    public var estimatedPipelineLatencyNanos: UInt64 {
        lock.withLock { _estimatedPipelineLatencyNanos }
    }

    // MARK: - Private

    private func updatePipelineEstimate(_ measuredNanos: UInt64) {
        let alpha = pipelineLatencySmoothingFactor
        let current = Double(_estimatedPipelineLatencyNanos)
        let measured = Double(measuredNanos)
        let smoothed = current * (1.0 - alpha) + measured * alpha
        _estimatedPipelineLatencyNanos = UInt64(smoothed)
    }

    private func machToNanos(_ ticks: UInt64) -> UInt64 {
        ticks * UInt64(timebaseInfo.numer) / UInt64(timebaseInfo.denom)
    }

    private func computeSummary() -> LatencySummary {
        guard !completedTimings.isEmpty else { return .zero }

        var totalRender: Double = 0
        var totalEncode: Double = 0
        var totalEnd2End: Double = 0
        let count = Double(completedTimings.count)

        for t in completedTimings {
            totalRender += t.renderLatencyMs
            totalEncode += t.encodeLatencyMs
            totalEnd2End += t.pipelineLatencyMs
        }

        return LatencySummary(
            renderMs: totalRender / count,
            encodeMs: totalEncode / count,
            endToEndMs: totalEnd2End / count,
            sampleCount: completedTimings.count
        )
    }

    private func computeDetailedStats() -> LatencyStats {
        guard completedTimings.count >= 2 else {
            return LatencyStats(
                avg: .zero,
                p50: .zero,
                p95: .zero,
                p99: .zero,
                jitterMs: 0,
                maxSpikeMs: 0,
                gpuAvgMs: 0
            )
        }

        let renderTimes = completedTimings.map(\.renderLatencyMs).sorted()
        let encodeTimes = completedTimings.map(\.encodeLatencyMs).sorted()
        let pipelineTimes = completedTimings.map(\.pipelineLatencyMs).sorted()

        let avg = computeSummary()

        func percentile(_ sorted: [Double], _ p: Double) -> Double {
            let index = max(0, min(sorted.count - 1, Int(Double(sorted.count - 1) * p)))
            return sorted[index]
        }

        let p50 = LatencySummary(
            renderMs: percentile(renderTimes, 0.50),
            encodeMs: percentile(encodeTimes, 0.50),
            endToEndMs: percentile(pipelineTimes, 0.50),
            sampleCount: completedTimings.count
        )
        let p95 = LatencySummary(
            renderMs: percentile(renderTimes, 0.95),
            encodeMs: percentile(encodeTimes, 0.95),
            endToEndMs: percentile(pipelineTimes, 0.95),
            sampleCount: completedTimings.count
        )
        let p99 = LatencySummary(
            renderMs: percentile(renderTimes, 0.99),
            encodeMs: percentile(encodeTimes, 0.99),
            endToEndMs: percentile(pipelineTimes, 0.99),
            sampleCount: completedTimings.count
        )

        // Jitter: standard deviation of pipeline latency
        let mean = avg.endToEndMs
        let variance = pipelineTimes.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(pipelineTimes.count)
        let jitter = sqrt(variance)

        let maxSpike = pipelineTimes.last ?? 0

        // Average GPU time
        let gpuTimesMs = completedTimings.compactMap { t -> Double? in
            guard t.gpuTimeNanos > 0 else { return nil }
            return Double(t.gpuTimeNanos) / 1_000_000.0
        }
        let gpuAvg = gpuTimesMs.isEmpty ? 0 : gpuTimesMs.reduce(0, +) / Double(gpuTimesMs.count)

        return LatencyStats(
            avg: avg,
            p50: p50,
            p95: p95,
            p99: p99,
            jitterMs: jitter,
            maxSpikeMs: maxSpike,
            gpuAvgMs: gpuAvg
        )
    }
}

// MARK: - Supporting Types

struct FrameTiming {
    let frameIndex: UInt64
    let renderStart: UInt64
    let timebaseInfo: mach_timebase_info_data_t
    var renderEnd: UInt64 = 0
    var encodeEnd: UInt64 = 0
    var sendTime: UInt64 = 0
    var displayConfirmed: UInt64 = 0
    var questDisplayTime: UInt64 = 0
    var gpuTimeNanos: UInt64 = 0

    var renderLatencyMs: Double {
        guard renderEnd > renderStart else { return 0 }
        return machToMs(renderEnd - renderStart)
    }

    var encodeLatencyMs: Double {
        guard encodeEnd > renderEnd else { return 0 }
        return machToMs(encodeEnd - renderEnd)
    }

    /// Total Mac-side pipeline latency: render start → send complete.
    var pipelineLatencyMs: Double {
        let end = sendTime > 0 ? sendTime : (encodeEnd > 0 ? encodeEnd : renderEnd)
        guard end > renderStart else { return 0 }
        return machToMs(end - renderStart)
    }

    /// Full end-to-end including Quest decode (if confirmed).
    var endToEndLatencyMs: Double {
        guard displayConfirmed > renderStart else { return pipelineLatencyMs }
        return machToMs(displayConfirmed - renderStart)
    }

    private func machToMs(_ ticks: UInt64) -> Double {
        let nanos = Double(ticks) * Double(timebaseInfo.numer) / Double(timebaseInfo.denom)
        return nanos / 1_000_000.0
    }
}

public struct LatencySummary: Sendable {
    public let renderMs: Double
    public let encodeMs: Double
    public let endToEndMs: Double
    public let sampleCount: Int

    public static let zero = LatencySummary(renderMs: 0, encodeMs: 0, endToEndMs: 0, sampleCount: 0)
}

/// Detailed latency statistics with percentiles and jitter.
public struct LatencyStats: Sendable {
    public let avg: LatencySummary
    public let p50: LatencySummary
    public let p95: LatencySummary
    public let p99: LatencySummary
    public let jitterMs: Double
    public let maxSpikeMs: Double
    public let gpuAvgMs: Double
}
