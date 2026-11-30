import XCTest
@testable import CaptureCore

final class WhiteBalanceTests: XCTestCase {
    private let offered: [UInt16] = [0x00, 0x11, 0x12, 0x13, 0x14, 0x21, 0x22, 0x23, 0x24, 0x30, 0x01, 0x100, 0x101, 0x102, 0x103]

    private func make(_ mode: UInt16, modeSettable: Bool = true, kelvin: Int = 5500, kelvinSettable: Bool = true) -> WhiteBalance {
        WhiteBalance(mode: mode, modes: offered, modeSettable: modeSettable, kelvin: kelvin, kelvinSettable: kelvinSettable,
                     kelvinMin: 2500, kelvinMax: 9900, kelvinStep: 100)
    }

    private let menu: [UInt16] = [0x00, 0x30, 0x100, 0x11, 0x12, 0x13, 0x14, 0x21, 0x22, 0x23, 0x24, 0x01, 0x101, 0x102, 0x103]

    func testMenuHasAutoFlashAndColorTempFirstThenTheCamerasOrder() {
        for mode in offered { XCTAssertEqual(make(mode).menuModes, menu) }
    }

    func testMenuLeavesOutFirstModesTheCameraDoesNotOffer() {
        var wb = make(0x0011)
        wb.modes = [0x11, 0x00, 0x12]
        XCTAssertEqual(wb.menuModes, [0x00, 0x11, 0x12])
    }

    func testMenuAlwaysHasTheCurrentMode() {
        XCTAssertEqual(make(0x7777).menuModes, menu + [0x7777])
    }

    /// Every mode seen on the A7R V (2026-11-30) has a real name, and no two names are the same.
    func testEveryModeTheCameraReportedHasAName() {
        let names = offered.map(WhiteBalance.name)
        XCTAssertFalse(names.contains { $0.hasPrefix("Other") })
        XCTAssertEqual(Set(names).count, offered.count)
    }

    func testKelvinOnlyInColorTemp() {
        XCTAssertTrue(make(WhiteBalance.colorTemp).canChangeKelvin)
        XCTAssertFalse(make(WhiteBalance.colorTemp, kelvinSettable: false).canChangeKelvin)
        for mode in offered where mode != WhiteBalance.colorTemp { XCTAssertFalse(make(mode).canChangeKelvin) }
        var noRange = make(WhiteBalance.colorTemp)
        noRange.kelvinStep = 0
        XCTAssertFalse(noRange.canChangeKelvin)
    }

    func testNearestKelvin() {
        let wb = make(WhiteBalance.colorTemp)
        XCTAssertEqual(wb.nearestKelvin(to: 5549), 5500)
        XCTAssertEqual(wb.nearestKelvin(to: 5550), 5600)
        XCTAssertEqual(wb.nearestKelvin(to: -5), 2500)
        XCTAssertEqual(wb.nearestKelvin(to: 99999), 9900)
        var uneven = wb
        uneven.kelvinMax = 9950
        XCTAssertEqual(uneven.nearestKelvin(to: 9950), 9900)
    }

    func testText() {
        XCTAssertEqual(WhiteBalance.name(0x0000), "Auto")
        XCTAssertEqual(WhiteBalance.name(0x0012), "Shade")
        XCTAssertEqual(WhiteBalance.name(0x0101), "Custom 1")
        XCTAssertEqual(WhiteBalance.name(0x7777), "Other (0x7777)")
        XCTAssertEqual(make(0x0100).kelvinText, "5500")
        XCTAssertEqual(make(0x0100, kelvin: 0).kelvinText, "low")
        XCTAssertEqual(make(0x0100, kelvin: 0xFFFF).kelvinText, "high")
    }
}
