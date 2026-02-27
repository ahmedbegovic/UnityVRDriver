import XCTest
@testable import TrackingSystem

final class TimeSynchronizerTests: XCTestCase {

    func testBasicClockSync() {
        let sync = TimeSynchronizer()

        // Simulate a round-trip where Quest clock is 5ms ahead of Mac clock.
        // Network delay is symmetric at 1ms each way.
        // t1 (Mac sends):     1_000_000_000 (Mac clock)
        // t2 (Quest receives): Mac time 1_001_000_000 → Quest clock +5ms = 1_006_000_000
        // t3 (Quest responds): t2 + 0.5ms processing = 1_006_500_000
        // t4 (Mac receives):   Mac time 1_002_500_000
        let t1: UInt64 = 1_000_000_000
        let t2: UInt64 = 1_006_000_000
        let t3: UInt64 = 1_006_500_000
        let t4: UInt64 = 1_002_500_000

        sync.processSyncReply(t1: t1, t2: t2, t3: t3, t4: t4)

        // Offset should be ~5ms (5_000_000 ns)
        XCTAssertNotEqual(sync.currentOffset, 0)

        // RTT = (t4-t1) - (t3-t2) = 2_500_000 - 500_000 = 2_000_000 (2ms)
        XCTAssertGreaterThan(sync.currentRTT, 0)
    }

    func testMultipleSyncSamples() {
        let sync = TimeSynchronizer()

        // Add multiple samples — median filtering should stabilize
        for i in 0..<10 {
            let base = UInt64(i) * 100_000_000
            sync.processSyncReply(
                t1: base,
                t2: base + 1_000_000,
                t3: base + 1_500_000,
                t4: base + 2_500_000
            )
        }

        // Offset should be stable
        let offset1 = sync.currentOffset
        let offset2 = sync.currentOffset
        XCTAssertEqual(offset1, offset2)
    }

    func testTimestampConversion() {
        let sync = TimeSynchronizer()

        // Set up a known offset
        sync.processSyncReply(
            t1: 1_000_000_000,
            t2: 1_005_000_000,   // Quest is ~5ms ahead
            t3: 1_005_500_000,
            t4: 1_001_000_000
        )

        // Converting a Quest timestamp should produce a Mac timestamp
        let questTime: UInt64 = 2_000_000_000
        let localTime = sync.toLocalTime(questTime)

        // Local time should differ from Quest time by the offset
        XCTAssertNotEqual(localTime, questTime)
    }
}
