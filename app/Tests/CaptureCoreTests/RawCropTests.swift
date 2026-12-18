import XCTest
@testable import CaptureCore

final class RawCropTests: XCTestCase {
    /// An A7R V ARW shot at 4:3, as ExifTool reports it with -n (9600x6376 raw, 3:2 default crop, 4:3 camera crop).
    private let a7rv4x3 = RawGeometry(defaultOrigin: "32 20", defaultSize: "9504 6336", cameraOrigin: "560 20", cameraSize: "8448 6336")!

    private func assertCrop(_ crop: RawCrop?, top: Double, left: Double, bottom: Double, right: Double,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let c = try XCTUnwrap(crop, file: file, line: line)
        for (got, want) in [(c.top, top), (c.left, left), (c.bottom, bottom), (c.right, right)] {
            XCTAssertEqual(got, want, accuracy: 1e-6, file: file, line: line)
        }
    }

    func testCameraCropIsTheFourByThreeAreaAsFractionsOfTheDefaultCrop() throws {
        // 528 px each side of 8448 inside 9504: the values Camera Raw showed as the camera's framing.
        try assertCrop(a7rv4x3.crop(.camera), top: 0, left: 528.0 / 9504, bottom: 1, right: 8976.0 / 9504)
    }

    func testFourByFiveIsTheLargestCentredFiveByFourInsideTheCameraCrop() throws {
        // 7920 x 6336 (5:4), centred in the 8448-wide 4:3 area: starts 528 + 264 = 792 px in.
        try assertCrop(a7rv4x3.crop(.fourByFiveCentred), top: 0, left: 792.0 / 9504, bottom: 1, right: 8712.0 / 9504)
    }

    func testWholeSensorMeansNoCameraCropAndAFourByFiveInsideTheWholeSensor() throws {
        let full = try XCTUnwrap(RawGeometry(defaultOrigin: "32 20", defaultSize: "9504 6336", cameraOrigin: "-", cameraSize: "-"))
        XCTAssertNil(full.cameraCrop)
        XCTAssertNil(full.crop(.camera))
        try assertCrop(full.crop(.fourByFiveCentred), top: 0, left: 792.0 / 9504, bottom: 1, right: 8712.0 / 9504)
        // A camera crop that is the whole default area is no crop either.
        let same = RawGeometry(defaultCrop: full.defaultCrop, cameraCrop: full.defaultCrop)
        XCTAssertNil(same.crop(.camera))
    }

    func testFourByFiveCanSitAnywhereAlongTheRoomLeftOver() throws {
        // 7920 wide inside the 8448-wide 4:3 area leaves 528 px: all of it on the right at 0, on the left at 1.
        try assertCrop(a7rv4x3.crop(.fourByFive(CropPosition(x: 0, y: 0.5))), top: 0, left: 528.0 / 9504, bottom: 1, right: 8448.0 / 9504)
        try assertCrop(a7rv4x3.crop(.fourByFive(CropPosition(x: 1, y: 0.5))), top: 0, left: 1056.0 / 9504, bottom: 1, right: 8976.0 / 9504)
        // The frame fills the height, so a vertical position changes nothing; out-of-range values are clamped.
        try assertCrop(a7rv4x3.crop(.fourByFive(CropPosition(x: 0.5, y: 0))), top: 0, left: 792.0 / 9504, bottom: 1, right: 8712.0 / 9504)
        XCTAssertEqual(CropPosition(x: -1, y: 2), CropPosition(x: 0, y: 1))
    }

    func testFourByFiveInASquareCameraCropIsLimitedByTheWidth() throws {
        // 1:1: 6336 x 6336 centred in 9504 x 6336. The 5:4 frame is 6336 x 5068.8, centred vertically.
        let square = RawGeometry(defaultCrop: CGRect(x: 32, y: 20, width: 9504, height: 6336),
                                 cameraCrop: CGRect(x: 32 + 1584, y: 20, width: 6336, height: 6336))
        try assertCrop(square.crop(.camera), top: 0, left: 1584.0 / 9504, bottom: 1, right: 7920.0 / 9504)
        try assertCrop(square.crop(.fourByFiveCentred), top: 0.1, left: 1584.0 / 9504, bottom: 0.9, right: 7920.0 / 9504)
    }

    func testFourByFiveInAPortraitAreaIsPortrait() {
        let r = RawGeometry.fourByFive(in: CGRect(x: 0, y: 0, width: 300, height: 600))
        XCTAssertEqual(r.width / r.height, 0.8, accuracy: 1e-9)
        XCTAssertEqual(r, CGRect(x: 0, y: 112.5, width: 300, height: 375))
    }

    func testUnusableExifToolOutput() {
        XCTAssertNil(RawGeometry(defaultOrigin: "-", defaultSize: "-", cameraOrigin: "-", cameraSize: "-"))
        XCTAssertNil(RawGeometry(defaultOrigin: "0 0", defaultSize: "0 6336", cameraOrigin: "-", cameraSize: "-"))
        let noCamera = RawGeometry(defaultOrigin: "0 0", defaultSize: "100 50", cameraOrigin: "1 2", cameraSize: "junk")
        XCTAssertNil(noCamera?.cameraCrop)
    }

    func testSidecarCropIsReadableByExifTool() async throws {
        let tool = try XCTUnwrap(ExifTool.locate(bundledResources: nil), "ExifTool is required for this test")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("crop-\(UUID().uuidString).xmp")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = XMPSidecar.make(description: "café", crop: a7rv4x3.crop(.fourByFiveCentred))
        XCTAssertTrue(XMLParser(data: data).parse())
        try data.write(to: url)
        let out = try await tool.run(["-n", "-f", "-p",
                                      "$XMP-crs:HasCrop|$XMP-crs:CropTop|$XMP-crs:CropLeft|$XMP-crs:CropBottom|$XMP-crs:CropRight|$XMP-crs:CropAngle|$XMP-dc:Description",
                                      url.path])
        XCTAssertEqual(out.trimmingCharacters(in: .whitespacesAndNewlines), "True|0.000000|0.083333|1.000000|0.916667|0|café")
    }

    func testSidecarWithoutCropHasNoCameraRawSettings() {
        let text = String(decoding: XMPSidecar.make(description: "x"), as: UTF8.self)
        XCTAssertFalse(text.contains("crs:"))
    }
}
