import XCTest
@testable import CaptureCore

final class BatteryTextTests: XCTestCase {
    func testPercentOnBattery() {
        // As the A7R V reported on 2026-12-19: 0x64 then 0x35, with level 5 (4/4 bars) and 4.
        XCTAssertEqual(BatteryText.reading(remain: 0x64, level: 5), .init(text: "Battery 100 %", low: false))
        XCTAssertEqual(BatteryText.reading(remain: 0x35, level: 4), .init(text: "Battery 53 %", low: false))
    }
    func testLowBelowTwentyPercent() {
        XCTAssertEqual(BatteryText.reading(remain: 19, level: 1)?.low, true)
        XCTAssertEqual(BatteryText.reading(remain: 20, level: 2)?.low, false)
        XCTAssertEqual(BatteryText.reading(remain: 0, level: nil)?.low, true)
    }
    func testUSBPowerIsNeverLow() {
        XCTAssertEqual(BatteryText.reading(remain: 10, level: 0x10002), .init(text: "Battery 10 % · USB power", low: false))
        XCTAssertEqual(BatteryText.reading(remain: 0xFFFF, level: 0x10000), .init(text: "USB power", low: false))
    }
    func testNoOrUnknownBattery() {
        XCTAssertEqual(BatteryText.reading(remain: 0xFFFF, level: 0xFFFF_FFFE)?.text, "No battery")
        XCTAssertEqual(BatteryText.reading(remain: 50, level: 0xFFFF_FFFD)?.text, "Battery not recognised")
    }
    func testNothingToShow() {
        XCTAssertNil(BatteryText.reading(remain: nil, level: nil))
        XCTAssertNil(BatteryText.reading(remain: 0xFFFF, level: 5))
    }
}
