import Foundation

/// Formats raw Sony SDK exposure values for display (encodings per the SDK's RemoteCli sample).
public enum ExposureText {
    /// F-number: value is 100 x f ("F5.6", "F8"). A lens that does not report its aperture sends one of the SDK's markers
    /// just below 0x10000 (0xFFFD iris close, 0xFFFE unknown, 0xFFFF nothing to display, also seen as -1): "F: Not Avail".
    /// 0 means no reading yet: nil, so the readout leaves the aperture out.
    public static func aperture(_ v: UInt64) -> String? {
        let f = UInt16(truncatingIfNeeded: v)
        if f == 0 { return nil }
        if f >= 0xFFF0 { return "F: Not Avail" }
        return f % 100 == 0 ? "F\(f / 100)" : String(format: "F%.1f", Double(f) / 100)
    }

    /// Shutter speed: high 16 bits numerator, low 16 bits denominator ("1/250", "0.8\"", "2\""). 0 = bulb.
    public static func shutter(_ v: UInt64) -> String? {
        let raw = UInt32(truncatingIfNeeded: v)
        if raw == 0 { return "Bulb" }
        if raw == 0xFFFFFFFF { return nil }
        let num = raw >> 16, den = raw & 0xFFFF
        if den == 0 { return nil }
        if num == 1 { return "1/\(den)" }
        if num % den == 0 { return "\(num / den)\"" }
        return String(format: "%.1f\"", Double(num) / Double(den))
    }

    /// Shutter speed in seconds (same encoding as `shutter`). Nil for bulb (0) and for no reading.
    public static func shutterSeconds(_ v: UInt64) -> Double? {
        let raw = UInt32(truncatingIfNeeded: v)
        if raw == 0 || raw == 0xFFFFFFFF { return nil }
        let num = raw >> 16, den = raw & 0xFFFF
        return den == 0 ? nil : Double(num) / Double(den)
    }

    /// How long to wait after the full press for the camera to report the photo, given the shutter speed read then
    /// (nil if it could not be read). The exposure itself, plus as long again for long-exposure noise reduction (a dark
    /// frame of the same length), on top of `base`. Bulb ends when the press is released, so it gets just `base`; with
    /// no reading, assume the longest timed speed, 30 s.
    public static func captureTimeout(shutter v: UInt64?, base: Double) -> Double {
        guard let v else { return base + 2 * 30 }
        if UInt32(truncatingIfNeeded: v) == 0 { return base }
        return base + 2 * (shutterSeconds(v) ?? 30)
    }

    /// ISO: low 24 bits the value, 0xFFFFFF = auto; bits 24-27 are a noise-reduction mode, 28-31 an extended flag.
    public static func iso(_ v: UInt64) -> String? {
        let raw = UInt32(truncatingIfNeeded: v)
        let value = raw & 0x00FFFFFF
        if raw == 0xFFFFFFFF { return nil }
        return value == 0x00FFFFFF ? "ISO Auto" : "ISO \(value)"
    }

    /// Signed EV in thousandths (exposure compensation, metered-manual level): "+0.7", "-1.3", "0.0".
    public static func ev(_ v: UInt64) -> String {
        let t = Double(Int16(truncatingIfNeeded: v)) / 1000
        if abs(t) < 0.05 { return "0.0" }
        return String(format: "%+.1f", t)
    }
}
