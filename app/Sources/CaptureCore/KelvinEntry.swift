import Foundation

/// The text of the color temperature field: follows the camera, except while the user is typing.
public struct KelvinEntry: Equatable {
    public var text: String
    /// The text last put in the field by the app. When `text` differs, the user has typed something.
    private var shown: String

    public init(_ wb: WhiteBalance) {
        text = wb.kelvinText
        shown = text
    }

    private mutating func show(_ new: String) {
        text = new
        shown = new
    }

    /// The camera reports `new`. Does not disturb text the user is in the middle of typing.
    public mutating func follow(_ new: String, focused: Bool) {
        if !focused || text == shown { show(new) }
    }

    /// The user pressed Return or left the field. Returns the kelvin to send, or nil if there is nothing to send.
    public mutating func commit(_ wb: WhiteBalance) -> Int? {
        guard text != shown else { return nil }
        guard let wanted = Int(text.trimmingCharacters(in: .whitespaces)), wb.canChangeKelvin else {
            show(wb.kelvinText)
            return nil
        }
        return apply(wanted, wb)
    }

    /// An arrow click: one step up (1) or down (-1), from what is typed if the user is typing.
    public mutating func step(_ direction: Int, _ wb: WhiteBalance) -> Int? {
        guard wb.canChangeKelvin else { return nil }
        let base = text == shown ? wb.kelvin : Int(text.trimmingCharacters(in: .whitespaces)) ?? wb.kelvin
        return apply(wb.nearestKelvin(to: base) + direction * wb.kelvinStep, wb)
    }

    private mutating func apply(_ wanted: Int, _ wb: WhiteBalance) -> Int? {
        let kelvin = wb.nearestKelvin(to: wanted)
        show(String(kelvin))
        return kelvin == wb.kelvin ? nil : kelvin
    }
}
