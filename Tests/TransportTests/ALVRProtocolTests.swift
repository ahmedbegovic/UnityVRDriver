import XCTest
@testable import QuestTransport

final class ALVRProtocolTests: XCTestCase {

    // MARK: - BincodeWriter / BincodeReader

    func testBincodeRoundTripIntegers() throws {
        var writer = BincodeWriter()
        writer.writeU8(42)
        writer.writeU16(1234)
        writer.writeU32(0xDEADBEEF)
        writer.writeU64(0x0102030405060708)

        var reader = BincodeReader(data: writer.data)
        XCTAssertEqual(try reader.readU8(), 42)
        XCTAssertEqual(try reader.readU16(), 1234)
        XCTAssertEqual(try reader.readU32(), 0xDEADBEEF)
        XCTAssertEqual(try reader.readU64(), 0x0102030405060708)
        XCTAssertTrue(reader.isAtEnd)
    }

    func testBincodeRoundTripFloats() throws {
        var writer = BincodeWriter()
        writer.writeF32(3.14)
        writer.writeF64(2.71828)

        var reader = BincodeReader(data: writer.data)
        XCTAssertEqual(try reader.readF32(), 3.14, accuracy: 0.001)
        XCTAssertEqual(try reader.readF64(), 2.71828, accuracy: 0.00001)
    }

    func testBincodeRoundTripBool() throws {
        var writer = BincodeWriter()
        writer.writeBool(true)
        writer.writeBool(false)

        var reader = BincodeReader(data: writer.data)
        XCTAssertTrue(try reader.readBool())
        XCTAssertFalse(try reader.readBool())
    }

    func testBincodeRoundTripString() throws {
        var writer = BincodeWriter()
        writer.writeString("Hello, ALVR!")

        var reader = BincodeReader(data: writer.data)
        XCTAssertEqual(try reader.readString(), "Hello, ALVR!")
    }

    func testBincodeRoundTripBytes() throws {
        let original = Data([0xCA, 0xFE, 0xBA, 0xBE])
        var writer = BincodeWriter()
        writer.writeBytes(original)

        var reader = BincodeReader(data: writer.data)
        let decoded = try reader.readBytes()
        XCTAssertEqual(decoded, original)
    }

    func testBincodeReaderThrowsOnUnexpectedEnd() {
        let data = Data([0x01, 0x02])
        var reader = BincodeReader(data: data)
        XCTAssertThrowsError(try reader.readU32())
    }

    // MARK: - Discovery Packet

    func testDiscoveryPacketRoundTrip() {
        let protocolID: UInt64 = 0x1234567890ABCDEF
        let hostname = "Quest-3-Pro"

        let response = ALVRDiscoveryPacket.serverResponse(
            protocolID: protocolID,
            hostname: hostname
        )
        XCTAssertEqual(response.count, ALVRConstants.handshakeSize)

        let parsed = ALVRDiscoveryPacket.deserialize(from: response)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.protocolID, protocolID)
        XCTAssertEqual(parsed?.hostname, hostname)
    }

    func testDiscoveryPacketRejectsTooShort() {
        let data = Data([0x41, 0x4C, 0x56, 0x52]) // Just "ALVR", too short
        XCTAssertNil(ALVRDiscoveryPacket.deserialize(from: data))
    }

    func testDiscoveryPacketRejectsBadMagic() {
        var data = Data(count: ALVRConstants.handshakeSize)
        data[0] = 0xFF // Bad magic
        XCTAssertNil(ALVRDiscoveryPacket.deserialize(from: data))
    }

    // MARK: - Server Control Packets

    func testServerControlStartStreamSerialization() {
        let packet = ALVRServerControlPacket.startStream
        let data = packet.serialize()

        // Should start with variant tag 0
        var reader = BincodeReader(data: data)
        XCTAssertEqual(try? reader.readVariant(), 0)
    }

    func testServerControlDecoderConfigSerialization() {
        let configBuffer = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00]) // SPS NAL
        let packet = ALVRServerControlPacket.decoderConfig(codec: .h264, configBuffer: configBuffer)
        let data = packet.serialize()

        var reader = BincodeReader(data: data)
        XCTAssertEqual(try? reader.readVariant(), 2) // decoderConfig variant
        XCTAssertEqual(try? reader.readU8(), 0) // h264 codec
        let decoded = try? reader.readBytes()
        XCTAssertEqual(decoded, configBuffer)
    }

    func testServerControlKeepaliveSerialization() {
        let packet = ALVRServerControlPacket.keepAlive
        let data = packet.serialize()

        var reader = BincodeReader(data: data)
        XCTAssertEqual(try? reader.readVariant(), 3)
    }

    func testServerControlServerTimeSerialization() {
        let timestamp: UInt64 = 1_000_000_000
        let packet = ALVRServerControlPacket.serverTime(timestamp)
        let data = packet.serialize()

        var reader = BincodeReader(data: data)
        XCTAssertEqual(try? reader.readVariant(), 4)
        XCTAssertEqual(try? reader.readU64(), timestamp)
    }

    // MARK: - Client Control Packets

    func testClientControlStreamReady() throws {
        var writer = BincodeWriter()
        writer.writeVariant(0)

        let packet = try ALVRClientControlPacket.deserialize(from: writer.data)
        if case .streamReady = packet {} else {
            XCTFail("Expected streamReady, got \(packet)")
        }
    }

    func testClientControlRequestIdr() throws {
        var writer = BincodeWriter()
        writer.writeVariant(1)

        let packet = try ALVRClientControlPacket.deserialize(from: writer.data)
        if case .requestIdr = packet {} else {
            XCTFail("Expected requestIdr, got \(packet)")
        }
    }

    func testClientControlBattery() throws {
        var writer = BincodeWriter()
        writer.writeVariant(3)
        writer.writeU64(12345)
        writer.writeF32(0.85)
        writer.writeBool(true)

        let packet = try ALVRClientControlPacket.deserialize(from: writer.data)
        if case .battery(let deviceID, let gauge, let isPlugged) = packet {
            XCTAssertEqual(deviceID, 12345)
            XCTAssertEqual(gauge, 0.85, accuracy: 0.001)
            XCTAssertTrue(isPlugged)
        } else {
            XCTFail("Expected battery, got \(packet)")
        }
    }

    func testClientControlUnknownVariant() throws {
        var writer = BincodeWriter()
        writer.writeVariant(999)

        let packet = try ALVRClientControlPacket.deserialize(from: writer.data)
        if case .unknown(let variant) = packet {
            XCTAssertEqual(variant, 999)
        } else {
            XCTFail("Expected unknown, got \(packet)")
        }
    }

    // MARK: - Stream Shard Header

    func testStreamShardHeaderRoundTrip() throws {
        let original = ALVRStreamShardHeader(
            packetIndex: 42,
            streamID: ALVRStreamID.video.rawValue,
            shardIndex: 3,
            shardsCount: 10
        )

        let data = original.serialize()
        XCTAssertEqual(data.count, ALVRStreamShardHeader.size)

        let decoded = try ALVRStreamShardHeader.deserialize(from: data)
        XCTAssertEqual(decoded.packetIndex, 42)
        XCTAssertEqual(decoded.streamID, ALVRStreamID.video.rawValue)
        XCTAssertEqual(decoded.shardIndex, 3)
        XCTAssertEqual(decoded.shardsCount, 10)
    }

    // MARK: - Video Header

    func testVideoHeaderRoundTrip() throws {
        let original = ALVRVideoHeader(
            timestampNs: 1_000_000_000,
            isIDR: true,
            frameIndex: 100
        )

        let data = original.serialize()
        XCTAssertEqual(data.count, ALVRVideoHeader.size)

        let decoded = try ALVRVideoHeader.deserialize(from: data)
        XCTAssertEqual(decoded.timestampNs, 1_000_000_000)
        XCTAssertTrue(decoded.isIDR)
        XCTAssertEqual(decoded.frameIndex, 100)
    }

    // MARK: - TCP Length-Delimited Framing

    func testFramingRoundTrip() {
        let payload = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        let framed = ALVRFraming.frame(payload)

        // Should be 4 bytes length prefix + 5 bytes payload
        XCTAssertEqual(framed.count, 9)

        // Verify big-endian length prefix
        let length = framed.withUnsafeBytes { ptr in
            UInt32(bigEndian: ptr.loadUnaligned(as: UInt32.self))
        }
        XCTAssertEqual(length, 5)
    }

    func testFrameAccumulatorSingleFrame() {
        let acc = ALVRFrameAccumulator()
        let payload = Data([0xAA, 0xBB, 0xCC])
        let framed = ALVRFraming.frame(payload)

        let frames = acc.append(framed)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0], payload)
    }

    func testFrameAccumulatorMultipleFrames() {
        let acc = ALVRFrameAccumulator()
        let payload1 = Data([0x01, 0x02])
        let payload2 = Data([0x03, 0x04, 0x05])

        var combined = ALVRFraming.frame(payload1)
        combined.append(ALVRFraming.frame(payload2))

        let frames = acc.append(combined)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0], payload1)
        XCTAssertEqual(frames[1], payload2)
    }

    func testFrameAccumulatorPartialData() {
        let acc = ALVRFrameAccumulator()
        let payload = Data(repeating: 0xAA, count: 100)
        let framed = ALVRFraming.frame(payload)

        // Send first half
        let half = framed.prefix(50)
        let frames1 = acc.append(Data(half))
        XCTAssertEqual(frames1.count, 0) // Not enough data

        // Send second half
        let rest = framed.suffix(framed.count - 50)
        let frames2 = acc.append(Data(rest))
        XCTAssertEqual(frames2.count, 1)
        XCTAssertEqual(frames2[0], payload)
    }
}
