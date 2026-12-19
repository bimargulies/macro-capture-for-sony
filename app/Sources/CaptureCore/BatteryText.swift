import Foundation

/// Formats the camera's battery properties for display (encodings per the SDK's CrDeviceProperty.h).
public enum BatteryText {
    /// What the window shows, and whether to show it as a warning.
    public struct Reading: Equatable {
        public let text: String
        public let low: Bool
    }

    /// Below this, on battery, the reading is shown as low.
    public static let lowPercent: UInt64 = 20

    /// `remain` is BatteryRemain (0-100 %, 0xFFFF when the camera has no figure); `level` is BatteryLevel (bars,
    /// with 0x10000 added while the camera also runs on USB power; 0xFFFFFFFD a battery it does not recognise,
    /// 0xFFFFFFFE none fitted). Either may be missing. Nil when there is nothing worth showing.
    public static func reading(remain: UInt64?, level: UInt64?) -> Reading? {
        let level = level.map { UInt32(truncatingIfNeeded: $0) }
        switch level {
        case 0xFFFF_FFFE: return Reading(text: "No battery", low: false)
        case 0xFFFF_FFFD: return Reading(text: "Battery not recognised", low: false)
        default: break
        }
        let usbPower = level.map { $0 & 0xFFFF_0000 == 0x0001_0000 } ?? false
        let percent = remain.map { UInt16(truncatingIfNeeded: $0) }.flatMap { $0 <= 100 ? UInt64($0) : nil }
        switch (percent, usbPower) {
        case let (p?, true): return Reading(text: "Battery \(p) % · USB power", low: false)
        case let (p?, false): return Reading(text: "Battery \(p) %", low: p < lowPercent)
        case (nil, true): return Reading(text: "USB power", low: false)
        case (nil, false): return nil
        }
    }
}
