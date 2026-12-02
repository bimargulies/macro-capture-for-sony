import CCameraShim
import CaptureCore
import Foundation

/// The app's event log: `~/Library/Logs/Macro Capture for Sony/app.log` (the one before it is `app.1.log`).
/// Events also go to stdout, as before. Live-view statistics stay on stdout only (one line a second).
enum Log {
    static let file = LogFile(url: AppFolders.logs.appendingPathComponent("app.log"))

    static func note(_ message: String) {
        print(message)
        file.write(message)
    }

    /// Starts the log for this run and sends the shim's lines into it too.
    static func start() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        file.write("—— launched: version \(version) (\(build)), pid \(ProcessInfo.processInfo.processIdentifier), "
                   + ProcessInfo.processInfo.operatingSystemVersionString)
        CameraBridgeSetLogFunction { line in Log.file.write("shim: " + String(cString: line)) }
    }

    /// Copies crash reports macOS has written since the last run, logs a line for each, and returns the copies.
    static func collectCrashReports() -> [URL] {
        let collector = CrashReportCollector(sources: CrashReportCollector.systemReportFolders,
                                             destination: AppFolders.crashReports, processName: "Viewfinder")
        let copied = collector.collect()
        for url in copied {
            let summary = CrashReportSummary(contentsOf: url)
            note("crash report \(url.lastPathComponent): " + (summary.map { "\($0.timestamp ?? "?") \($0.line)" } ?? "unreadable"))
        }
        return copied
    }
}
