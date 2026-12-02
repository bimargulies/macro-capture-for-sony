import XCTest
@testable import CaptureCore

final class CrashReportsTests: XCTestCase {
    private var root: URL!
    private var reports: URL!
    private var retired: URL!
    private var kept: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("crashes-\(UUID().uuidString)")
        reports = root.appendingPathComponent("DiagnosticReports")
        retired = reports.appendingPathComponent("Retired")
        kept = root.appendingPathComponent("kept/crashes")
        try FileManager.default.createDirectory(at: retired, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// A cut-down report in the macOS format: a header line, then the body.
    private static let report = """
        {"app_name":"Viewfinder","timestamp":"2026-11-30 11:39:42.00 -0500","bundleID":"local.macro-capture-for-sony"}
        {
          "exception" : {"type" : "EXC_BAD_ACCESS", "signal" : "SIGSEGV"},
          "faultingThread" : 1,
          "threads" : [
            {"frames" : [{"imageIndex" : 0, "symbol" : "main"}]},
            {"frames" : [{"imageIndex" : 0, "imageOffset" : 12}, {"imageIndex" : 1, "symbol" : "darwin_submit_transfer"}]}
          ],
          "usedImages" : [{"name" : "Viewfinder"}, {"name" : "libusb-1.0.0.dylib"}]
        }
        """

    private func put(_ name: String, in folder: URL, modified: Date = Date()) throws {
        let url = folder.appendingPathComponent(name)
        try Self.report.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private var collector: CrashReportCollector {
        CrashReportCollector(sources: [reports, retired], destination: kept, processName: "Viewfinder")
    }

    func testCollectsOnlyThisAppsReportsFromBothFoldersOldestFirst() throws {
        try put("Viewfinder-2026-12-02-120000.ips", in: reports, modified: Date(timeIntervalSinceNow: -60))
        try put("Viewfinder-2026-11-30-113942.ips", in: retired, modified: Date(timeIntervalSinceNow: -86400))
        try put("ViewfinderHelper-2026-12-02-120000.ips", in: reports)
        try put("Safari-2026-12-02-120000.ips", in: reports)
        try put("Viewfinder-2026-12-02-120000.diag", in: reports)
        let copied = collector.collect()
        XCTAssertEqual(copied.map(\.lastPathComponent),
                       ["Viewfinder-2026-11-30-113942.ips", "Viewfinder-2026-12-02-120000.ips"])
        XCTAssertEqual(try String(contentsOf: copied[0], encoding: .utf8), Self.report)
    }

    func testDoesNotCollectTheSameReportTwiceEvenAfterItIsRetired() throws {
        try put("Viewfinder-2026-12-02-120000.ips", in: reports)
        XCTAssertEqual(collector.collect().count, 1)
        XCTAssertEqual(collector.collect(), [])
        try FileManager.default.moveItem(at: reports.appendingPathComponent("Viewfinder-2026-12-02-120000.ips"),
                                         to: retired.appendingPathComponent("Viewfinder-2026-12-02-120000.ips"))
        XCTAssertEqual(collector.collect(), [])
    }

    func testMissingFoldersFindNothing() {
        let none = CrashReportCollector(sources: [root.appendingPathComponent("nope")], destination: kept, processName: "Viewfinder")
        XCTAssertEqual(none.collect(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path))
    }

    func testSummaryNamesTheExceptionAndTheInnermostNamedFrame() throws {
        let summary = try XCTUnwrap(CrashReportSummary(text: Self.report))
        XCTAssertEqual(summary, CrashReportSummary(timestamp: "2026-11-30 11:39:42.00 -0500",
                                                   exception: "EXC_BAD_ACCESS (SIGSEGV)",
                                                   crashedIn: "darwin_submit_transfer in libusb-1.0.0.dylib"))
        XCTAssertEqual(summary.line, "EXC_BAD_ACCESS (SIGSEGV) in darwin_submit_transfer in libusb-1.0.0.dylib")
    }

    func testSummaryOfSomethingElseIsNil() {
        XCTAssertNil(CrashReportSummary(text: "not a report"))
        XCTAssertNil(CrashReportSummary(text: "{}\nnot json"))
        XCTAssertEqual(CrashReportSummary(text: "{}\n{}")?.line, "unknown exception")
    }
}
