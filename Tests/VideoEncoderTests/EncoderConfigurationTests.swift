import XCTest
@testable import VideoEncoder

final class EncoderConfigurationTests: XCTestCase {

    func testDefaultConfiguration() {
        let config = EncoderConfiguration()
        XCTAssertEqual(config.width, 4128)
        XCTAssertEqual(config.height, 2208)
        XCTAssertEqual(config.frameRate, 90)
        XCTAssertEqual(config.eyeWidth, 2064)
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
