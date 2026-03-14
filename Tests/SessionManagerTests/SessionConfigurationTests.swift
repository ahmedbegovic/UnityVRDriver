import XCTest
@testable import SessionManager

final class SessionConfigurationTests: XCTestCase {

    func testDefaultConfigurationUsesQuestFriendlyH264() {
        let config = SessionConfiguration()

        XCTAssertEqual(config.effectiveCodec, .h264)
        XCTAssertEqual(config.toConfigPacket().codec, 0)
        XCTAssertEqual(config.toEncoderConfig().codec, .h264)
    }

    func testH264RemainsSelectedWhenResolutionFitsHardwareLimit() {
        let config = SessionConfiguration(
            eyeWidth: 1920,
            eyeHeight: 1920,
            refreshRate: 72,
            bitrateKbps: 80_000,
            codec: .h264
        )

        XCTAssertEqual(config.effectiveCodec, .h264)
        XCTAssertEqual(config.toConfigPacket().codec, 0)
        XCTAssertEqual(config.toEncoderConfig().codec, .h264)
    }

    func testOversizedH264ConfigurationPromotesToHEVC() {
        let config = SessionConfiguration(
            eyeWidth: 2064,
            eyeHeight: 2208,
            refreshRate: 90,
            bitrateKbps: 150_000,
            codec: .h264
        )

        XCTAssertEqual(config.effectiveCodec, .hevc)
        XCTAssertEqual(config.toConfigPacket().codec, 1)
        XCTAssertEqual(config.toEncoderConfig().codec, .hevc)
    }
}
