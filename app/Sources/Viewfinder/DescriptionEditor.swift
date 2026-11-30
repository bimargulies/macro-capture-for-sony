import SwiftUI

/// Opens the description editor. The icon is filled when there is a description; the tooltip shows it.
struct DescriptionButton: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        let text = settings.photoDescription
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        Button { model.editDescription() } label: {
            Label("Description…", systemImage: isEmpty ? "text.bubble" : "text.bubble.fill")
        }
        .disabled(model.editingDescription)
        .help(isEmpty ? "No description. Click to write the one saved with each captured photo." : text)
    }
}

/// The multi-line description editor, over the picture. OK keeps the text; Cancel leaves it as it was.
/// The keys (⌘↩ and Esc) are handled by the app delegate's event monitor.
struct DescriptionEditor: View {
    @ObservedObject var model: CameraModel
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.35).contentShape(Rectangle()).onTapGesture {}  // keeps clicks from the picture
            VStack(alignment: .leading, spacing: 8) {
                Text("Description").font(.headline)
                // A late edit must not reopen an editor that has just closed.
                TextEditor(text: Binding(get: { model.descriptionDraft ?? "" },
                                         set: { if model.editingDescription { model.descriptionDraft = $0 } }))
                    .font(.body)
                    .focused($focused)
                    .frame(minHeight: 80, maxHeight: 220)
                HStack {
                    Text("Saved with each captured photo.").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Button("Cancel") { model.finishDescription(save: false) }.help("Drop the changes (Esc)")
                    Button("OK") { model.finishDescription(save: true) }
                        .buttonStyle(.borderedProminent)
                        .help("Save the description (⌘↩)")
                }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: 520)
            .padding(20)
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}
