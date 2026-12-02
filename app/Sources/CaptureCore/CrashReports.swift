import Foundation

/// Copies macOS crash reports for this app into a folder of our own, where they are not lost or sent away unseen.
/// macOS writes `<process>-<date>.ips` into `~/Library/Logs/DiagnosticReports` and moves it into `Retired`
/// once it has been sent to Apple; both are searched. A report is new if the destination has no file of its name.
public struct CrashReportCollector {
    public let sources: [URL]
    public let destination: URL
    public let processName: String

    public init(sources: [URL], destination: URL, processName: String) {
        self.sources = sources
        self.destination = destination
        self.processName = processName
    }

    /// The system's report folders for the current user.
    public static var systemReportFolders: [URL] {
        let reports = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        return [reports, reports.appendingPathComponent("Retired", isDirectory: true)]
    }

    /// Copies the reports not collected before and returns the copies, oldest first.
    public func collect() -> [URL] {
        let fm = FileManager.default
        var found: [String: URL] = [:]
        for folder in sources {
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where name.hasPrefix(processName + "-") && name.hasSuffix(".ips") && found[name] == nil {
                found[name] = folder.appendingPathComponent(name)
            }
        }
        let fresh = found.filter { !fm.fileExists(atPath: destination.appendingPathComponent($0.key).path) }
        guard !fresh.isEmpty else { return [] }
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var copied: [URL] = []
        for (name, source) in fresh {
            let target = destination.appendingPathComponent(name)
            if (try? fm.copyItem(at: source, to: target)) != nil { copied.append(target) }
        }
        return copied.sorted { Self.modified($0) < Self.modified($1) }
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}

/// The few facts worth a log line from a macOS `.ips` crash report: a JSON header line, then a JSON body.
public struct CrashReportSummary: Equatable {
    /// As the report gives it, e.g. "2026-11-30 11:39:42.00 -0500".
    public var timestamp: String?
    /// E.g. "EXC_BAD_ACCESS (SIGSEGV)".
    public var exception: String?
    /// The innermost named frame of the crashed thread, e.g. "darwin_submit_transfer in libusb-1.0.0.dylib".
    public var crashedIn: String?

    public init(timestamp: String? = nil, exception: String? = nil, crashedIn: String? = nil) {
        self.timestamp = timestamp
        self.exception = exception
        self.crashedIn = crashedIn
    }

    /// Nil if the file cannot be read or is not in the JSON report format.
    public init?(contentsOf url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        self.init(text: text)
    }

    public init?(text: String) {
        guard let newline = text.firstIndex(of: "\n"),
              let header = Self.object(String(text[..<newline])),
              let body = Self.object(String(text[text.index(after: newline)...])) else { return nil }
        timestamp = header["timestamp"] as? String
        if let exc = body["exception"] as? [String: Any], let type = exc["type"] as? String {
            exception = (exc["signal"] as? String).map { "\(type) (\($0))" } ?? type
        }
        if let index = body["faultingThread"] as? Int,
           let threads = body["threads"] as? [[String: Any]], threads.indices.contains(index),
           let frames = threads[index]["frames"] as? [[String: Any]],
           let frame = frames.first(where: { $0["symbol"] is String }), let symbol = frame["symbol"] as? String {
            let images = body["usedImages"] as? [[String: Any]] ?? []
            let image = (frame["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil }
            crashedIn = image.map { "\(symbol) in \($0)" } ?? symbol
        }
    }

    /// One line, e.g. "EXC_BAD_ACCESS (SIGSEGV) in darwin_submit_transfer in libusb-1.0.0.dylib".
    public var line: String {
        [exception ?? "unknown exception", crashedIn.map { "in " + $0 }].compactMap { $0 }.joined(separator: " ")
    }

    private static func object(_ json: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }
}
