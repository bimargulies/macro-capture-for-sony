import XCTest
@testable import CaptureCore

final class CameraBackendChoiceTests: XCTestCase {
    func testNothingOnUSBUsesTheSDK() {
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: []), .sonySDK)
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: [" "]), .sonySDK)
    }

    func testListedModelUsesTheSDK() {
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: ["ILCE-7RM5"]), .sonySDK)
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: ["ilce-7rm5 "]), .sonySDK)
    }

    func testUnlistedModelUsesGPhoto() {
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: ["ILCE-7M3"]), .gphoto2)
    }

    func testSonyDevicesThatAreNotCamerasUseTheSDK() {
        // A card reader, or a camera whose USB mode hides its model name.
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: ["USB Bus-powered Device"]), .sonySDK)
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: ["MRW-G2"]), .sonySDK)
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: ["USB Bus-powered Device", "ILCE-7M3"]), .gphoto2)
    }

    func testBothConnectedPrefersTheSDK() {
        XCTAssertEqual(CameraBackendKind.choose(sonyUSBProducts: ["ILCE-7M3", "ILCE-7RM5"]), .sonySDK)
    }

    func testWhiteBalanceCodesRoundTrip() {
        // The A7 III's list, as libgphoto2 reports it.
        let ptp: [UInt16] = [2, 4, 32785, 32784, 6, 32769, 32770, 32771, 32772, 7, 32816, 32786, 32800, 32801, 32802]
        let sdk = ptp.compactMap(PTPWhiteBalance.sdkMode(ptp:))
        XCTAssertEqual(sdk.count, ptp.count)
        XCTAssertEqual(PTPWhiteBalance.sdkMode(ptp: 2), 0x0000)
        XCTAssertEqual(PTPWhiteBalance.sdkMode(ptp: 32786), WhiteBalance.colorTemp)
        XCTAssertEqual(sdk.compactMap(PTPWhiteBalance.ptpMode(sdk:)), ptp)
        XCTAssertNil(PTPWhiteBalance.sdkMode(ptp: 0x1234))
    }

    func testValues() {
        XCTAssertEqual(PTPValue.shutter(262_154), 0x0004_000A)  // 4/10 s
        XCTAssertEqual(ExposureText.shutter(PTPValue.shutter(262_154)), "0.4\"")
        XCTAssertEqual(PTPValue.shutter(Double(Float(4_294_967_295))), 0xFFFF_FFFF)
        XCTAssertEqual(PTPValue.shutter(0), 0)
        XCTAssertEqual(ExposureText.ev(PTPValue.signed16(-700)), "-0.7")
        XCTAssertEqual(ExposureText.ev(PTPValue.signed16(1300)), "+1.3")
    }
}
