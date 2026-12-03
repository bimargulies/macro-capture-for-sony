import Foundation

/// Which library drives the camera. Sony's SDK only knows recent bodies; older ones (e.g. the A7 III) answer
/// libgphoto2, which speaks Sony's older PC Remote protocol.
public enum CameraBackendKind: String, Sendable {
    case sonySDK = "Sony SDK"
    case gphoto2 = "gphoto2"

    /// The SDK's model list (`CrCameraDeviceModelList` in v2.02.00), as the cameras name themselves over USB.
    public static let sdkModels: Set<String> = [
        "ILCE-7RM4", "ILCE-9M2", "ILCE-7C", "ILCE-7SM3", "ILCE-1", "ILCE-7RM4A", "DSC-RX0M2", "ILCE-7M4",
        "ILME-FX3", "ILME-FX30", "ILME-FX6", "ILCE-7RM5", "ZV-E1", "ILCE-6700", "ILCE-7CM2", "ILCE-7CR",
        "ILX-LR1", "MPC-2610", "ILCE-9M3", "ZV-E10M2", "PXW-Z200", "HXR-NX800", "ILCE-1M2", "ILME-FX3A",
        "BRC-AM7", "ILME-FR7", "ILME-FX2", "DSC-RX1RM3", "ILCE-7M5", "PXW-Z300", "PXW-Z380", "ILCE-7RM6",
    ]

    /// The prefixes of Sony camera model names (Alpha, cinema, Cyber-shot, ZV). Other Sony USB devices, such as card
    /// readers or a camera in a mode that hides its model ("USB Bus-powered Device"), say nothing about the backend.
    public static let cameraPrefixes = ["ILCE-", "ILME-", "ILX-", "DSC-", "ZV-"]

    /// Picks the backend from the product names of the Sony devices on USB: libgphoto2 only when a Sony camera model
    /// the SDK does not know is plugged in and no model it knows is. Otherwise the SDK, which also covers a camera
    /// on the network or one whose model name is not on USB.
    public static func choose(sonyUSBProducts: [String]) -> CameraBackendKind {
        let names = sonyUSBProducts.map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        if names.contains(where: sdkModels.contains) { return .sonySDK }
        let unlistedCamera = names.contains { name in cameraPrefixes.contains { name.hasPrefix($0) } }
        return unlistedCamera ? .gphoto2 : .sonySDK
    }
}

/// Sony's PTP white-balance codes (what libgphoto2 reports) and the SDK's `CrWhiteBalanceSetting` codes (what
/// `WhiteBalance` uses) name the same modes differently.
public enum PTPWhiteBalance {
    private static let ptpToSDK: [UInt16: UInt16] = [
        0x0002: 0x0000,  // Auto
        0x8030: 0x0001,  // Underwater Auto
        0x0004: 0x0011,  // Daylight
        0x8011: 0x0012,  // Shade
        0x8010: 0x0013,  // Cloudy
        0x0006: 0x0014,  // Incandescent
        0x0005: 0x0020,  // Fluorescent
        0x8001: 0x0021,  // Fluorescent warm white
        0x8002: 0x0022,  // Fluorescent cool white
        0x8003: 0x0023,  // Fluorescent day white
        0x8004: 0x0024,  // Fluorescent daylight
        0x0007: 0x0030,  // Flash
        0x8012: 0x0100,  // Color temperature
        0x8020: 0x0101,  // Custom 1
        0x8021: 0x0102,  // Custom 2
        0x8022: 0x0103,  // Custom 3
    ]
    private static let sdkToPTP = Dictionary(uniqueKeysWithValues: ptpToSDK.map { ($0.value, $0.key) })

    public static func sdkMode(ptp: UInt16) -> UInt16? { ptpToSDK[ptp] }
    public static func ptpMode(sdk: UInt16) -> UInt16? { sdkToPTP[sdk] }
}

/// Turns raw PTP property values, as libgphoto2 hands them over, into the SDK's encodings (which for exposure are
/// the same numbers: the SDK passes Sony's PTP values through).
public enum PTPValue {
    /// A shutter speed arrives as a float, which cannot hold 0xFFFFFFFF ("no reading") exactly.
    public static func shutter(_ value: Double) -> UInt64 {
        value >= 4_294_967_040 ? 0xFFFF_FFFF : UInt64(max(0, value.rounded()))
    }

    /// Exposure compensation arrives signed ("-700"); the SDK's value is the same 16 bits, unsigned.
    public static func signed16(_ value: Int64) -> UInt64 {
        UInt64(UInt16(truncatingIfNeeded: value))
    }
}
