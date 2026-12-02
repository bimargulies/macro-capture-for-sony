import Foundation

/// An append-only text log, one timestamped line per event, safe to call from any thread.
/// Each line is written straight to the file (no buffering), so the lines before a crash survive.
/// When the file passes `maxBytes` it is renamed to `<name>.1.<ext>` (replacing the older one) and a new file starts.
public final class LogFile {
    public let url: URL
    private let maxBytes: Int
    private let clock: () -> Date
    private let lock = NSLock()
    private var handle: FileHandle?
    private var size = 0
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    public init(url: URL, maxBytes: Int = 1_000_000, clock: @escaping () -> Date = Date.init) {
        self.url = url
        self.maxBytes = maxBytes
        self.clock = clock
    }

    /// The previous file, kept after a rotation.
    public var previousURL: URL {
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent().appendingPathComponent(base + ".1" + (ext.isEmpty ? "" : "." + ext))
    }

    /// Appends one line (line breaks in `message` become spaces). Failures are ignored: logging must never stop the app.
    public func write(_ message: String) {
        let flat = message.split(whereSeparator: \.isNewline).joined(separator: " ")
        lock.lock()
        defer { lock.unlock() }
        let line = Data((formatter.string(from: clock()) + " " + flat + "\n").utf8)
        if handle == nil { open() }
        if size > 0 && size + line.count > maxBytes {
            rotate()
        }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: line)
            size += line.count
        } catch {
            self.handle = nil  // reopened on the next write
        }
    }

    private func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        try? fm.removeItem(at: previousURL)
        try? fm.moveItem(at: url, to: previousURL)
        open()
    }
}
