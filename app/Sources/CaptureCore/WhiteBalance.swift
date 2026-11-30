/// The camera's white balance, as it reports it. Raw values are the SDK's `CrWhiteBalanceSetting`.
public struct WhiteBalance: Equatable {
    public static let colorTemp: UInt16 = 0x0100
    /// The modes at the top of the menu: Auto, Flash, Color Temp.
    private static let first: [UInt16] = [0x0000, 0x0030, colorTemp]

    public var mode: UInt16
    /// The modes the camera offers, in its order.
    public var modes: [UInt16]
    /// The camera accepts a mode change right now.
    public var modeSettable: Bool
    public var kelvin: Int
    /// The camera accepts a color temperature right now.
    public var kelvinSettable: Bool
    public var kelvinMin: Int
    public var kelvinMax: Int
    public var kelvinStep: Int

    public init(mode: UInt16, modes: [UInt16], modeSettable: Bool, kelvin: Int, kelvinSettable: Bool, kelvinMin: Int, kelvinMax: Int, kelvinStep: Int) {
        self.mode = mode
        self.modes = modes
        self.modeSettable = modeSettable
        self.kelvin = kelvin
        self.kelvinSettable = kelvinSettable
        self.kelvinMin = kelvinMin
        self.kelvinMax = kelvinMax
        self.kelvinStep = kelvinStep
    }

    /// The menu entries: what the camera offers, with Auto, Flash and Color Temp first and the rest in the camera's
    /// order, plus the current mode if the camera's list lacks it.
    public var menuModes: [UInt16] {
        let all = modes.contains(mode) ? modes : modes + [mode]
        return Self.first.filter(all.contains) + all.filter { !Self.first.contains($0) }
    }
    public var canChangeKelvin: Bool {
        mode == Self.colorTemp && kelvinSettable && kelvinStep > 0 && kelvinMin < kelvinMax
    }

    /// The nearest color temperature the camera accepts.
    public func nearestKelvin(to wanted: Int) -> Int {
        guard kelvinStep > 0, kelvinMin <= kelvinMax else { return kelvin }
        let clamped = min(max(wanted, kelvinMin), kelvinMax)
        let steps = (clamped - kelvinMin + kelvinStep / 2) / kelvinStep
        return min(kelvinMin + steps * kelvinStep, kelvinMin + (kelvinMax - kelvinMin) / kelvinStep * kelvinStep)
    }

    /// 0 and 0xFFFF are the camera's "below the minimum" and "above the maximum".
    public var kelvinText: String {
        switch kelvin {
        case 0: return "low"
        case 0xFFFF: return "high"
        default: return String(kelvin)
        }
    }

    public static func name(_ mode: UInt16) -> String {
        names[mode] ?? "Other (0x" + String(mode, radix: 16) + ")"
    }

    private static let names: [UInt16: String] = [
        0x0000: "Auto", 0x0001: "Underwater Auto",
        0x0011: "Daylight", 0x0012: "Shade", 0x0013: "Cloudy", 0x0014: "Incandescent",
        0x0020: "Fluorescent", 0x0021: "Fluor. Warm White", 0x0022: "Fluor. Cool White",
        0x0023: "Fluor. Day White", 0x0024: "Fluor. Daylight",
        0x0030: "Flash", 0x0100: "Color Temp",
        0x0101: "Custom 1", 0x0102: "Custom 2", 0x0103: "Custom 3", 0x0104: "Custom"
    ]
}
