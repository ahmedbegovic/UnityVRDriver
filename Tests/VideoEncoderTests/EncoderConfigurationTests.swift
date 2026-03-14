import XCTest
@testable import VideoEncoder

final class EncoderConfigurationTests: XCTestCase {

    func testDefaultConfiguration() {
        let config = EncoderConfiguration()
        XCTAssertEqual(config.width, 2880)
        XCTAssertEqual(config.height, 1584)
        XCTAssertEqual(config.frameRate, 72)
        XCTAssertEqual(config.eyeWidth, 1440)
    }

    func testUSBConfiguration() {
        let config = EncoderConfiguration.forUSB()
        XCTAssertEqual(config.bitrate, 200_000_000)
    }

    func testWiFiConfiguration() {
        let config = EncoderConfiguration.forWiFi()
        XCTAssertEqual(config.bitrate, 100_000_000)
    }

    func testEyeResolutionDerivation() {
        let config = EncoderConfiguration(width: 4000, height: 2000)
        XCTAssertEqual(config.eyeWidth, 2000)
        XCTAssertEqual(config.eyeHeight, 2000)
    }
}
