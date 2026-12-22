import Darwin
import Foundation

/// The Adaptalux window's answer to a Focus request.
public struct FocusReply: Equatable, Sendable {
    public let ok: Bool
    /// Whether Focus is on (for this app) after the request.
    public let focus: Bool
    public let message: String
}

public enum FocusLinkError: Error, CustomStringConvertible, Equatable {
    case notRunning
    case failed(String)

    public var description: String {
        switch self {
        case .notRunning: return "The Adaptalux window is not running (Focus needs it: it holds the pods' Bluetooth link)."
        case .failed(let why): return "The Adaptalux window did not answer properly (\(why))."
        }
    }
}

/// Talks to the Adaptalux lighting window (github.com/bimargulies/adaptalux-control) over its local Unix
/// socket. Focus there puts every lighting pod that is not in boost into boost; ending it undoes just that.
/// One JSON object per line each way: `{"focus": true}` -> `{"ok": true, "focus": true, "message": "..."}`.
/// The connection stays open while the app runs; the window ends Focus by itself if it drops, so a quit or
/// crash here cannot leave the pods boosted.
///
/// Calls block (up to `timeout`), so make them off the main thread. They are serialized.
public final class FocusLink: @unchecked Sendable {
    public static let defaultPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/adaptalux-control/control.sock").path

    private let path: String
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var buffer = Data()

    /// The window may take a few seconds per pod, so the default timeout is generous.
    public init(path: String = FocusLink.defaultPath, timeout: TimeInterval = 15) {
        self.path = path
        self.timeout = timeout
    }

    deinit { closeSocket() }

    /// Asks for Focus on or off and waits for the window's answer.
    public func request(focus: Bool) throws -> FocusReply {
        lock.lock()
        defer { lock.unlock() }
        let line = Data((focus ? "{\"focus\": true}\n" : "{\"focus\": false}\n").utf8)
        let reused = fd >= 0
        do {
            return try exchange(line)
        } catch FocusLinkError.failed(let why) where reused && why == Self.closedWhy {
            // The window was restarted since the last request; one fresh connection.
            closeSocket()
            return try exchange(line)
        } catch {
            closeSocket()
            throw error
        }
    }

    /// Drops the connection (the window then ends Focus if it was on).
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        closeSocket()
    }

    // MARK: Socket

    private static let closedWhy = "connection closed"

    private func exchange(_ line: Data) throws -> FocusReply {
        if fd < 0 { try open() }
        let sent = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard sent == line.count else { throw FocusLinkError.failed(Self.closedWhy) }
        return try Self.parse(readLine())
    }

    private func open() throws {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw FocusLinkError.failed("socket: \(String(cString: strerror(errno)))") }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - timeout.rounded(.down)) * 1_000_000))
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString.map { UInt8(bitPattern: $0) }
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(s)
            throw FocusLinkError.failed("socket path too long: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            Darwin.close(s)
            throw FocusLinkError.notRunning  // no socket file, or nobody listening on it
        }
        fd = s
        buffer = Data()
    }

    private func readLine() throws -> Data {
        var chunk = [UInt8](repeating: 0, count: 1024)
        while true {
            if let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<nl]
                buffer = Data(buffer[buffer.index(after: nl)...])
                return Data(line)
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                throw FocusLinkError.failed(Self.closedWhy)
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                throw FocusLinkError.failed("no answer within \(Int(timeout)) s")
            } else {
                throw FocusLinkError.failed(String(cString: strerror(errno)))
            }
        }
    }

    private func closeSocket() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
        buffer = Data()
    }

    static func parse(_ line: Data) throws -> FocusReply {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let ok = obj["ok"] as? Bool, let focus = obj["focus"] as? Bool else {
            throw FocusLinkError.failed("unreadable reply: \(String(decoding: line, as: UTF8.self))")
        }
        return FocusReply(ok: ok, focus: focus, message: obj["message"] as? String ?? "")
    }
}
