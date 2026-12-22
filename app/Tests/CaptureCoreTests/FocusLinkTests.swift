import Darwin
import XCTest
@testable import CaptureCore

/// A one-connection-at-a-time stand-in for the Adaptalux window: answers each line with `reply(line)`.
private final class FakeWindow {
    let path: String
    private let listener: Int32
    private(set) var received: [String] = []
    private let lock = NSLock()

    init(reply: @escaping (String) -> String?) throws {
        path = "/tmp/focus-\(UUID().uuidString.prefix(8)).sock"
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString.map { UInt8(bitPattern: $0) }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, size) } }
        XCTAssertEqual(bound, 0)
        listen(listener, 4)
        let fd = listener
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { return }
                var pending = Data()
                var chunk = [UInt8](repeating: 0, count: 256)
                while true {
                    let n = read(c, &chunk, chunk.count)
                    if n <= 0 { break }
                    pending.append(contentsOf: chunk[0..<n])
                    while let nl = pending.firstIndex(of: 10) {
                        let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                        pending = Data(pending[pending.index(after: nl)...])
                        self?.record(line)
                        guard let answer = reply(line) else { close(c); break }
                        _ = (answer + "\n").utf8CString.withUnsafeBufferPointer { write(c, $0.baseAddress, $0.count - 1) }
                    }
                }
                close(c)
            }
        }
    }

    private func record(_ line: String) { lock.lock(); received.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return received }

    func stop() { close(listener); unlink(path) }
}

final class FocusLinkTests: XCTestCase {
    func testRequestsAndParsesReplies() throws {
        let window = try FakeWindow { line in
            line.contains("true") ? #"{"ok": true, "focus": true, "message": "boost on: fred"}"#
                : #"{"ok": true, "focus": false, "message": "boost off: fred"}"#
        }
        defer { window.stop() }
        let link = FocusLink(path: window.path, timeout: 2)
        XCTAssertEqual(try link.request(focus: true), FocusReply(ok: true, focus: true, message: "boost on: fred"))
        XCTAssertEqual(try link.request(focus: false), FocusReply(ok: true, focus: false, message: "boost off: fred"))
        XCTAssertEqual(window.lines, [#"{"focus": true}"#, #"{"focus": false}"#])
    }

    func testNoWindowIsNotRunning() {
        let link = FocusLink(path: "/tmp/no-such-focus-\(UUID().uuidString.prefix(8)).sock", timeout: 1)
        XCTAssertThrowsError(try link.request(focus: true)) { XCTAssertEqual($0 as? FocusLinkError, .notRunning) }
    }

    func testReconnectsOnceAfterTheWindowDroppedTheConnection() throws {
        var answered = 0
        let window = try FakeWindow { _ in
            answered += 1
            return answered == 2 ? nil : #"{"ok": true, "focus": true, "message": ""}"#  // drops the 2nd request
        }
        defer { window.stop() }
        let link = FocusLink(path: window.path, timeout: 2)
        XCTAssertTrue(try link.request(focus: true).ok)
        XCTAssertTrue(try link.request(focus: true).ok)  // dropped, then sent again on a fresh connection
        XCTAssertEqual(window.lines.count, 3)
    }

    func testUnreadableReply() {
        XCTAssertThrowsError(try FocusLink.parse(Data("hello".utf8)))
        XCTAssertEqual(try FocusLink.parse(Data(#"{"ok": false, "focus": false, "message": "no pod is connected"}"#.utf8)),
                       FocusReply(ok: false, focus: false, message: "no pod is connected"))
    }
}
