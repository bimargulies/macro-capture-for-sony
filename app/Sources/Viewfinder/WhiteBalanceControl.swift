import CaptureCore
import SwiftUI

/// The white balance modes the camera offers, and the color temperature in Color Temp mode.
struct WhiteBalanceControl: View {
    @ObservedObject var model: CameraModel

    var body: some View {
        if model.state == .connected, let wb = model.whiteBalance {
            HStack(spacing: 6) {
                Text("WB").foregroundColor(.secondary).fixedSize()
                Picker("White balance", selection: Binding(get: { wb.mode }, set: { model.setWhiteBalance(mode: $0) })) {
                    ForEach(wb.menuModes, id: \.self) { Text(WhiteBalance.name($0)).tag($0) }
                }
                .labelsHidden().fixedSize()
                .disabled(!wb.modeSettable)
                .help(wb.modeSettable ? "The camera's white balance." : "The camera is not accepting white balance changes now.")
                if wb.mode == WhiteBalance.colorTemp { KelvinField(model: model, wb: wb) }
            }
        }
    }
}

/// The color temperature in kelvin. Typing takes effect on Return or when the field loses the focus.
private struct KelvinField: View {
    @ObservedObject var model: CameraModel
    let wb: WhiteBalance
    @State private var entry: KelvinEntry
    @FocusState private var focused: Bool

    init(model: CameraModel, wb: WhiteBalance) {
        self.model = model
        self.wb = wb
        _entry = State(initialValue: KelvinEntry(wb))
    }

    var body: some View {
        HStack(spacing: 2) {
            TextField("K", text: $entry.text)
                .textFieldStyle(.roundedBorder).frame(width: 60).multilineTextAlignment(.trailing)
                .focused($focused)
                // The app delegate's Return key takes the focus away, so Return ends up here too.
                .onChange(of: focused) { isFocused in if !isFocused { send(entry.commit(wb)) } }
            Text("K").foregroundColor(.secondary)
            Stepper("Color temperature", onIncrement: { send(entry.step(1, wb)) }, onDecrement: { send(entry.step(-1, wb)) }).labelsHidden()
        }
        .disabled(!wb.canChangeKelvin)
        .help(wb.canChangeKelvin ? "Color temperature, \(wb.kelvinMin) to \(wb.kelvinMax) K in steps of \(wb.kelvinStep)."
                                 : "The camera is not accepting a color temperature now.")
        // Use the new value passed in: `wb` inside this closure is still the old one. A focused field
        // follows the camera too, unless the user is in the middle of typing.
        .onChange(of: wb.kelvinText) { new in entry.follow(new, focused: focused) }
    }

    private func send(_ kelvin: Int?) {
        if let kelvin { model.setWhiteBalance(kelvin: kelvin) }
    }
}
