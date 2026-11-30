import XCTest
@testable import CaptureCore

final class KelvinEntryTests: XCTestCase {
    private func make(_ kelvin: Int, settable: Bool = true) -> WhiteBalance {
        WhiteBalance(mode: WhiteBalance.colorTemp, modes: [WhiteBalance.colorTemp], modeSettable: true, kelvin: kelvin,
                     kelvinSettable: settable, kelvinMin: 2500, kelvinMax: 9900, kelvinStep: 100)
    }

    func testFollowsTheCamera() {
        var entry = KelvinEntry(make(2500))
        for (kelvin, focused) in [("9900", false), ("2600", true), ("2700", false)] {
            entry.follow(kelvin, focused: focused)
            XCTAssertEqual(entry.text, kelvin)
        }
    }

    func testDoesNotDisturbTyping() {
        var entry = KelvinEntry(make(2500))
        entry.text = "56"
        entry.follow("3000", focused: true)
        XCTAssertEqual(entry.text, "56")
        entry.follow("3000", focused: false)
        XCTAssertEqual(entry.text, "3000")
    }

    func testCommitSendsWhatTheCameraAccepts() {
        for (typed, sent) in [("9900", 9900), (" 5640 ", 5600), ("20000", 9900), ("1", 2500)] {
            var entry = KelvinEntry(make(5000))
            entry.text = typed
            XCTAssertEqual(entry.commit(make(5000)), sent)
            XCTAssertEqual(entry.text, String(sent))
        }
    }

    func testLeavingTheFieldWithoutTypingSendsNothing() {
        var entry = KelvinEntry(make(5000))
        XCTAssertNil(entry.commit(make(6000)))
    }

    func testBadTextGoesBackToTheCameraValue() {
        for typed in ["", "warm", "55.5"] {
            var entry = KelvinEntry(make(5000))
            entry.text = typed
            XCTAssertNil(entry.commit(make(5000)))
            XCTAssertEqual(entry.text, "5000")
        }
        var refused = KelvinEntry(make(5000))
        refused.text = "6000"
        XCTAssertNil(refused.commit(make(5000, settable: false)))
        XCTAssertEqual(refused.text, "5000")
    }

    func testSameValueIsNotSentAgain() {
        var entry = KelvinEntry(make(5000))
        entry.text = "5010"
        XCTAssertNil(entry.commit(make(5000)))
        XCTAssertEqual(entry.text, "5000")
    }

    func testSteps() {
        var entry = KelvinEntry(make(5000))
        XCTAssertEqual(entry.step(1, make(5000)), 5100)
        XCTAssertEqual(entry.step(-1, make(5100)), 5000)
        entry.text = "7000"
        XCTAssertEqual(entry.step(1, make(5000)), 7100)
        XCTAssertNil(entry.step(1, make(9900)))
        XCTAssertNil(entry.step(-1, make(2500)))
        XCTAssertNil(entry.step(1, make(5000, settable: false)))
    }
}
