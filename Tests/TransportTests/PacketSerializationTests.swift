import XCTest
@testable import QuestTransport

final class PacketSerializationTests: XCTestCase {

    func testHeaderRoundTrip() {
        let original = QuestPacketHeader(
            type: .videoFrame,
            payloadLength: 16384,
            sequenceNumber: 42
        )

        let data = original.serialize()
        XCTAssertEqual(data.count, QuestPacketHeader.size)

        let deserialized = QuestPacketHeader.deserialize(from: data)
        XCTAssertNotNil(deserialized)
        XCTAssertEqual(deserialized?.type, .videoFrame)
        XCTAssertEqual(deserialized?.payloadLength, 16384)
        XCTAssertEqual(deserialized?.sequenceNumber, 42)
    }

    func testHeaderRejectsBadMagic() {
        var data = Data(repeating: 0, count: QuestPacketHeader.size)
        // Write wrong magic
        data[0] = 0xFF
        data[1] = 0xFF
        data[2] = 0xFF
        data[3] = 0xFF

        let result = QuestPacketHeader.deserialize(from: data)
        XCTAssertNil(result)
    }

    func testHeaderRejectsTooShort() {
        let data = Data(repeating: 0, count: 8)
        let result = QuestPacketHeader.deserialize(from: data)
        XCTAssertNil(result)
    }

    func testConfigPacketRoundTrip() {
        let original = ConfigPacket(
            width: 4128,
            height: 2208,
            refreshRate: 90,
            codec: 0,
            bitrateKbps: 150_000
        )

        let data = original.serialize()
        let deserialized = ConfigPacket.deserialize(from: data)

        XCTAssertNotNil(deserialized)
        XCTAssertEqual(deserialized?.width, 4128)
        XCTAssertEqual(deserialized?.height, 2208)
        XCTAssertEqual(deserialized?.refreshRate, 90)
        XCTAssertEqual(deserialized?.codec, 0)
        XCTAssertEqual(deserialized?.bitrateKbps, 150_000)
    }

    func testTimeSyncPacketRoundTrip() {
        let original = TimeSyncPacket(
            t1: 1_000_000_000,
            t2: 1_001_000_000,
            t3: 1_001_500_000,
            t4: 1_002_500_000
        )

        let data = original.serialize()
        XCTAssertEqual(data.count, TimeSyncPacket.serializedSize)

        let deserialized = TimeSyncPacket.deserialize(from: data)
        XCTAssertNotNil(deserialized)
        XCTAssertEqual(deserialized?.t1, 1_000_000_000)
        XCTAssertEqual(deserialized?.t2, 1_001_000_000)
        XCTAssertEqual(deserialized?.t3, 1_001_500_000)
        XCTAssertEqual(deserialized?.t4, 1_002_500_000)
    }

    func testVideoFramePacketSerialization() {
        let payload = Data(repeating: 0xAB, count: 1024)
        let packet = VideoFramePacket(
            sequenceNumber: 100,
            frameIndex: 42,
            poseTimestamp: 999_000_000,
            encodedTimestamp: 999_500_000,
            isIDR: true,
            totalFragments: 3,
            fragmentIndex: 0,
            payload: payload
        )

        let data = packet.serialize()
        XCTAssertEqual(data.count, VideoFramePacket.headerSize + payload.count)
    }
}
