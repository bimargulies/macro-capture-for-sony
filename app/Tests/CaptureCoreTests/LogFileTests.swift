import XCTest
@testable import CaptureCore

final class LogFileTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("logfile-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func testWritesTimestampedLinesAndCreatesTheFolder() throws {
        let fixed = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T17:26:40Z"))
        let log = LogFile(url: dir.appendingPathComponent("sub/app.log"), clock: { fixed })
        log.write("first")
        log.write("two\nlines")
        let got = try lines(log.url)
        XCTAssertEqual(got.count, 2)
        XCTAssertTrue(got[0].hasSuffix(" first"))
        XCTAssertTrue(got[1].hasSuffix(" two lines"))
        // Local time, to the millisecond.
        let stamp = String(got[0].prefix(23))
        XCTAssertNotNil(stamp.range(of: #"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3}$"#, options: .regularExpression), stamp)
    }

    func testAppendsToAnExistingFile() throws {
        let url = dir.appendingPathComponent("app.log")
        LogFile(url: url).write("one")
        LogFile(url: url).write("two")
        XCTAssertEqual(try lines(url).map { String($0.split(separator: " ").last!) }, ["one", "two"])
    }

    func testRotatesIntoOnePreviousFile() throws {
        let log = LogFile(url: dir.appendingPathComponent("app.log"), maxBytes: 100)
        XCTAssertEqual(log.previousURL.lastPathComponent, "app.1.log")
        for i in 0..<10 { log.write("line \(i) padding padding") }  // about 50 bytes each
        let current = try lines(log.url), previous = try lines(log.previousURL)
        XCTAssertEqual(current.last.map { $0.hasSuffix("line 9 padding padding") }, true)
        XCTAssertEqual(previous.last.map { $0.hasSuffix("line 7 padding padding") }, true)
        XCTAssertLessThanOrEqual(try Data(contentsOf: log.url).count, 100)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("app.1.1.log").path))
    }

    func testConcurrentWritesKeepWholeLines() throws {
        let log = LogFile(url: dir.appendingPathComponent("app.log"))
        DispatchQueue.concurrentPerform(iterations: 200) { log.write("event \($0)") }
        let got = try lines(log.url)
        XCTAssertEqual(got.count, 200)
        XCTAssertEqual(Set(got.map { String($0.split(separator: " ").last!) }).count, 200)
    }
}
