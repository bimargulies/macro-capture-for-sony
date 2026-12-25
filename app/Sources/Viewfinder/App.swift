import AppKit
import CaptureCore
import SwiftUI

struct FrameViewRepresentable: NSViewRepresentable {
    let view: FrameView
    let quarterTurns: Int
    var cropGuide = false
    var cropPosition = CropPosition.centred
    var covered = false
    let hidden: Bool
    func makeNSView(context: Context) -> FrameView { view }
    func updateNSView(_ nsView: FrameView, context: Context) {
        nsView.quarterTurns = quarterTurns
        nsView.showCropGuide = cropGuide
        nsView.cropPosition = cropPosition
        nsView.covered = covered
        nsView.isHidden = hidden   // hidden views also drop their cursor rects
    }
}

/// Large millisecond clock for glass-to-glass latency tests: point the camera at this
/// window; the viewfinder shows an older copy of the clock, and the difference is the latency.
struct ClockOverlay: View {
    var body: some View {
        TimelineView(.animation) { _ in
            let ms = Int(Date().timeIntervalSinceReferenceDate * 1000) % 100000
            Text(String(format: "%02d.%03d", ms / 1000, ms % 1000))
                .font(.system(size: 64, weight: .bold, design: .monospaced))
                .foregroundColor(.green)
                .padding(8)
                .background(Color.black.opacity(0.7))
        }
    }
}

/// The half-press button works like the physical one: held while the mouse is down.
struct HalfPressButton: View {
    @ObservedObject var model: CameraModel
    @GestureState private var down = false
    var body: some View {
        Text("½")
            .font(.title2)
            .padding(.horizontal, 10).padding(.vertical, 2)
            .background(model.halfPressed ? Color.accentColor : Color.secondary.opacity(0.25))
            .foregroundColor(model.halfPressed ? .white : .primary)
            .cornerRadius(6)
            .opacity(model.state == .connected ? 1 : 0.4)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($down) { _, state, _ in state = true }
                    .onChanged { _ in model.setHalfPress(true) }
                    .onEnded { _ in model.setHalfPress(false) }
            )
            .help("Half-press: hold to focus and meter; the shutter button then fires immediately")
    }
}

struct ControlsView: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var settings: AppSettings

    private var connected: Bool { model.state == .connected }

    /// After a press, stackOpen has already flipped while the marker waits for unsaved photos.
    private var stackButtonTitle: String {
        if model.stackMarkerWaiting {
            if model.failedCount > 0 { return "Retry saving" }
            return model.stackOpen ? "Beginning stack…" : "Ending stack…"
        }
        return model.stackOpen ? "End stack" : "Begin stack"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker("Mode", selection: $settings.mode) {
                    Text("Exploring").tag(CaptureMode.exploring)
                    Text("Capture").tag(CaptureMode.capture)
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
                .labelsHidden()
                .help("Exploring keeps raw files in a local temporary folder. Capture adds the description and delivers them to the destination folder"
                    + (settings.destinationPath.isEmpty ? "." : ": \(settings.destinationPath)"))

                if settings.mode == .capture && settings.destinationPath.isEmpty {
                    Text("No destination folder (Settings, ⌘,)").foregroundColor(.red)
                }
                Spacer()
                if !model.exifToolAvailable {
                    Text("ExifTool not found (needed to read capture times)").foregroundColor(.red)
                }
                WhiteBalanceControl(model: model)
                DescriptionButton(model: model, settings: settings)
            }

            HStack(spacing: 12) {
                HalfPressButton(model: model)
                // Focus sits under the shutter: the row beside them is full.
                VStack(spacing: 4) {
                    Button("Shutter") { model.shoot() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!connected || model.awaitingCapture || model.editingDescription)
                        .help("Full press (Return or ⌘↩). Presses half-way first if you are not already holding the half-press.")
                    Toggle(isOn: Binding(get: { model.focusOn }, set: { _ in model.toggleFocus() })) {
                        Text(model.focusBusy ? "Focus…" : "Focus")
                    }
                    .toggleStyle(.button)
                    .tint(.orange)
                    .disabled(model.focusBusy || model.awaitingCapture)
                    .help("Puts the Adaptalux pods that are not in boost into boost, for a brighter view while focusing. "
                        + "Each shot turns the boost off first and back on after the exposure. Needs the Adaptalux window running. "
                        + "With the setting in Settings, Focus also turns the live view's reflection of the exposure settings off.")
                }
                .fixedSize()
                Button { settings.rotation = (settings.rotation + 3) % 4 } label: { Image(systemName: "rotate.left") }
                    .keyboardShortcut("[", modifiers: .command)
                    .help("Rotate the viewfinder image counter-clockwise (⌘[). Display only.")
                Button { settings.rotation = (settings.rotation + 1) % 4 } label: { Image(systemName: "rotate.right") }
                    .keyboardShortcut("]", modifiers: .command)
                    .help("Rotate the viewfinder image clockwise (⌘]). Display only.")
                Toggle("4×5", isOn: $settings.showCropGuide)
                    .toggleStyle(.button)
                    .help("Show an orange 4×5 crop frame on the live view, and record it as each photo's crop. It turns with the rotation: "
                        + "landscape, or portrait when rotated a quarter turn. Option-drag the frame to move it; Option-double-click to centre it.")
                if model.supportsMagnifier {
                    Text("Magnifier").foregroundColor(.secondary).fixedSize()
                    Picker("Magnifier", selection: Binding(get: { model.magnifierRatio },
                                                           set: { model.setMagnifier(ratio: $0) })) {
                        Text("Off").tag(UInt32(0))
                        ForEach(model.magnifierRatios, id: \.self) { Text("×" + String(format: "%.1f", Double($0) / 10)).tag($0) }
                    }
                    .pickerStyle(.segmented).frame(width: 190).labelsHidden()
                    .disabled(!connected || model.magnifierRatios.isEmpty)
                    .help("Focus magnifier. Click the picture to mark a spot (orange corners follow the mouse, gray corners stay), then choose a power to magnify there. "
                        + "Double-click the picture to mark a spot and magnify it at ×4.7. "
                        + "While magnified, click to switch between ×4.7 and ×9.3, and double-click (or Off, or Esc) to return.")
                } else {
                    Text("Zoom").foregroundColor(.secondary)
                    Button { model.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                        .keyboardShortcut("-", modifiers: .command)
                        .disabled(model.viewZoom <= 1)
                        .help("Zoom the live view out (⌘-)")
                    Button { model.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                        .keyboardShortcut("=", modifiers: .command)
                        .disabled(model.viewZoom >= (FrameView.zoomSteps.last ?? 1))
                        .help("Zoom the live view in (⌘+). This camera has no focus magnifier here, so this only enlarges the live-view "
                            + "picture it sends. Drag to move around; double-click the picture (or ×1, or Esc) to see it all.")
                    Button("×1") { model.zoomToFit() }
                        .disabled(model.viewZoom <= 1)
                        .help("Show the whole live view (Esc)")
                    Text(model.viewZoom <= 1 ? "" : "×" + String(format: "%g", Double(model.viewZoom)))
                        .monospacedDigit().foregroundColor(.secondary).frame(width: 28, alignment: .leading)
                }
                Button("") { model.unmagnify() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                Button(stackButtonTitle) { model.toggleStack() }
                    .disabled(!connected || settings.mode != .capture || (model.stackMarkerWaiting && model.failedCount == 0))
                    .help(model.stackMarkerWaiting
                          ? "The marker is written once every photo taken so far has been saved. If saving failed, this retries it."
                          : "Writes a black marker photo into the destination folder. Press again to close the stack.")
                    .fixedSize()
                if let count = model.stackCount {
                    // While a stack is open (or its closing marker waits), unsaved photos are still headed into it.
                    let inStack = model.stackOpen || model.stackMarkerWaiting
                    let photos = "\(count) photo" + (count == 1 ? "" : "s")
                    let saving = inStack && model.unsavedCount > 0
                    // Two short lines, so the row has room for everything else.
                    VStack(alignment: .leading, spacing: 0) {
                        if inStack {
                            Text("Stack: " + (saving ? "\(count) saved" : photos))
                            if saving { Text("\(model.unsavedCount) saving…") }
                        } else {
                            Text("Last stack:")
                            Text(photos)
                        }
                    }
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundColor(inStack ? .green : .secondary)
                        .fixedSize()
                        .help("Photos saved into the stack, between its opening and closing markers, and those still being saved.")
                }
                Spacer()
            }
        }
        .padding(10)
    }
}

/// Transfer progress, notes and errors, floating over the top right of the picture so that they never
/// change the size of the window or move the controls. Notes fade on their own; errors stay until dismissed.
struct StatusPopup: View {
    @ObservedObject var model: CameraModel
    private static let noteSeconds: UInt64 = 4

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let newest = model.collectedCrashReports.last {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundColor(.orange)
                    Text(crashText(newest)).fixedSize(horizontal: false, vertical: true)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([newest]) }
                    Button("Dismiss") { model.collectedCrashReports = [] }
                }
                .modifier(StatusPopupBackground())
            }
            if let err = model.errorMessage {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                    Text(err).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                    Button("Dismiss") { model.errorMessage = nil }
                }
                .modifier(StatusPopupBackground())
            }
            if model.shotsInFlight > 0 {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(model.awaitingCapture ? "waiting for the camera…" : "\(model.shotsInFlight) transferring")
                }
                .modifier(StatusPopupBackground())
                .allowsHitTesting(false)
            }
            if !model.lastMessage.isEmpty {
                Text(model.lastMessage).lineLimit(1).truncationMode(.middle)
                    .modifier(StatusPopupBackground())
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: 460, alignment: .trailing)
        .padding(10)
        .animation(.easeInOut(duration: 0.15), value: model.lastMessage)
        .animation(.easeInOut(duration: 0.15), value: model.errorMessage)
        .animation(.easeInOut(duration: 0.15), value: model.shotsInFlight)
        .animation(.easeInOut(duration: 0.15), value: model.collectedCrashReports)
        .task(id: model.lastMessage) {
            guard !model.lastMessage.isEmpty else { return }
            try? await Task.sleep(nanoseconds: Self.noteSeconds * 1_000_000_000)
            if !Task.isCancelled { model.lastMessage = "" }
        }
    }
}

extension StatusPopup {
    /// "The app crashed on Dec 2 at 12:20. The report is saved in …" (or "3 crash reports" for several).
    fileprivate func crashText(_ newest: URL) -> String {
        let count = model.collectedCrashReports.count
        let date = (try? newest.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            .map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "an earlier run"
        let lead = count == 1 ? "The app crashed (\(date))." : "Found \(count) crash reports; the latest is from \(date)."
        return lead + " Saved in ~/Library/Logs/\(AppFolders.logs.lastPathComponent)/crashes."
    }
}

private struct StatusPopupBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .shadow(radius: 3)
    }
}

struct ContentView: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var settings: AppSettings
    let showClock = CommandLine.arguments.contains("--clock")
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Picker("View", selection: $model.showViewer) {
                    Text("Capture").tag(false)
                    Text("Viewer").tag(true)
                }
                .pickerStyle(.segmented).frame(width: 200).labelsHidden()
                .help("Switch between the live view with the camera controls (⌘1) and the photos you have explored (⌘2). In Exploring mode, Tab switches too.")
                Button("") { model.showViewer = false }.keyboardShortcut("1", modifiers: .command)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                Button("") { model.showViewer = true }.keyboardShortcut("2", modifiers: .command)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                Spacer()
            }
            .padding(6)
            Divider()
            Group {
                if model.showViewer {
                    ViewerView(model: model, viewer: model.viewer, settings: settings)
                } else {
                    captureTab
                }
            }
            .overlay(alignment: .topTrailing) { StatusPopup(model: model) }
        }
        .background(WindowPlacementAccessor())
        .alert("Turn off Long Exposure NR?", isPresented: $model.offerLongExposureNROff) {
            Button("Turn Off") { model.turnOffLongExposureNR() }
            Button("Leave On", role: .cancel) {}
        } message: {
            Text("Long Exposure NR is on in the camera. With it on, the camera ignores every other press from this app "
                 + "after a long exposure (the app presses again when that happens, which adds about 2 s), and each "
                 + "exposure of 1 s or longer takes twice as long while the camera records a dark frame.")
        }
    }

    private var captureTab: some View {
        VStack(spacing: 0) {
            FrameViewRepresentable(view: model.frameView, quarterTurns: settings.rotation,
                                   cropGuide: settings.showCropGuide, cropPosition: settings.cropPosition,
                                   covered: model.editingDescription, hidden: false)
                .frame(minWidth: 360, minHeight: 360)
                .overlay(alignment: .topLeading) { if showClock { ClockOverlay() } }
                .overlay {
                    if model.state != .connected {
                        ZStack {
                            Color.black.opacity(0.6)
                            VStack(spacing: 12) {
                                Text(model.state == .reconnecting ? "Reconnecting…" : "Camera not connected")
                                    .font(.title2).foregroundColor(.white)
                                Text(model.status).font(.callout).foregroundColor(.gray)
                            }
                        }
                    }
                }
                .overlay {
                    // A green frame around the live view while a stack is open, so it is hard to forget.
                    if model.stackOpen {
                        Rectangle().strokeBorder(Color.green, lineWidth: 4).allowsHitTesting(false)
                    }
                }
                .overlay { if model.editingDescription { DescriptionEditor(model: model) } }
            Divider()
            ControlsView(model: model, settings: model.settings)
            Divider()
            HStack {
                Text(model.status)
                if !model.exposureLine.isEmpty {
                    Text(model.exposureLine).font(.system(.body, design: .monospaced)).padding(.leading, 12)
                }
                if let battery = model.battery {
                    Text(battery.text).foregroundColor(battery.low ? .red : .primary).padding(.leading, 12)
                }
                Spacer()
                if settings.showLiveViewStats {
                    Text(model.statsLine).font(.system(.caption, design: .monospaced))
                }
            }
            .padding(8)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section("Capture destination") {
                HStack {
                    Text(settings.destinationPath.isEmpty ? "Not set" : settings.destinationPath)
                        .lineLimit(1).truncationMode(.head)
                        .foregroundColor(settings.destinationPath.isEmpty ? .red : .primary)
                    Spacer()
                    Button("Choose…") { choose() }
                }
                Text("In capture mode, photos (and stack markers) are placed here as finished files. The importer watches this folder.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Folders") {
                LabeledContent("Staging", value: AppFolders.staging.path)
                LabeledContent("Exploring", value: AppFolders.exploring.path)
            }
            Section("Tools") {
                LabeledContent("ExifTool", value: model.exifToolAvailable ? "found" : "not found")
            }
            Section("Focus") {
                Toggle("Focus brightens the live view", isOn: $settings.focusButtonBrightensLiveView)
                    .onChange(of: settings.focusButtonBrightensLiveView) { _ in model.syncFocusLiveViewEffect() }
                    .disabled(!model.supportsLiveViewDisplayEffect)
                Text("With Focus on, the live view stops reflecting the exposure settings (Setting Effect OFF) — a brighter preview for low-light focusing. Restored when Focus goes off.")
                    .font(.caption).foregroundColor(.secondary)
                if !model.supportsLiveViewDisplayEffect {
                    Text("Not available with this camera.").font(.caption).foregroundColor(.orange)
                }
            }
            Section("Diagnostics") {
                HStack {
                    LabeledContent("Event log and crash reports", value: AppFolders.logs.path)
                        .lineLimit(1).truncationMode(.head)
                    Button("Show") {
                        try? FileManager.default.createDirectory(at: AppFolders.logs, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([Log.file.url])
                    }
                }
                Toggle("Show live view statistics", isOn: $settings.showLiveViewStats)
                Text("Frame rate, latency, decode time and dropped frames, at the bottom right of the Capture tab.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 450)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            settings.destinationPath = url.path
            model.retryFailed()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Stored properties initialize in order: this must stay above `model`, so a second copy exits before touching the SDK.
    private let singleInstance: Void = SingleInstance.enforce()
    private let logStarted: Void = Log.start()
    let model = CameraModel(isolatedDefaults: CommandLine.arguments.contains("--autotest")
                                || CommandLine.arguments.contains("--shuttertest"))
    private var sigSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        setvbuf(stdout, nil, _IOLBF, 0)  // line-buffer logs even when redirected
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        model.start()
        installDescriptionKeys()
        installTabSwitch()
        installShutterKey()

        // Always release the camera session, even on Ctrl-C / kill.
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            sigSources.append(src)
        }

        // --autotest <folder>: fire a few real shots through the whole pipeline, then quit.
        let argv = CommandLine.arguments
        if let i = argv.firstIndex(of: "--autotest"), i + 1 < argv.count {
            model.runAutoTest(destination: URL(fileURLWithPath: argv[i + 1], isDirectory: true))
        }
        // --shuttertest <folder> [count]: repeated presses at the camera's current exposure (see runShutterTest).
        if let i = argv.firstIndex(of: "--shuttertest"), i + 1 < argv.count {
            let count = i + 2 < argv.count ? Int(argv[i + 2]) ?? 3 : 3
            model.runShutterTest(destination: URL(fileURLWithPath: argv[i + 1], isDirectory: true), count: max(1, count))
        }

        // Optional: --seconds N quits automatically (for scripted measurements).
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--seconds"), i + 1 < args.count, let n = Double(args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + n) { NSApp.terminate(nil) }
        }
    }

    /// While the description editor is open, ⌘↩ is OK and Esc is Cancel. An event monitor, so that neither key
    /// reaches the shutter or magnifier shortcuts. Plain Return and Tab go to the text.
    private func installDescriptionKeys() {
        let returnKeyCodes: Set<UInt16> = [36, 76], escapeKeyCode: UInt16 = 53
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.model.editingDescription,
                  let window = event.window, window.title == ViewfinderApp.windowTitle, window.attachedSheet == nil
            else { return event }
            if let text = window.firstResponder as? NSTextView, text.hasMarkedText() { return event }
            let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
            if event.keyCode == escapeKeyCode && modifiers.isEmpty { self.model.finishDescription(save: false); return nil }
            if returnKeyCodes.contains(event.keyCode) && modifiers == .command {
                self.model.finishDescription(save: true)
                return nil
            }
            return event
        }
    }

    /// Tab flips between Capture and Viewer in Exploring mode. An event monitor, because a focused text
    /// field would otherwise take the key to move focus.
    private func installTabSwitch() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.shouldSwitchTabs(on: event) else { return event }
            self.model.showViewer.toggle()
            return nil
        }
    }

    /// Return (or the keypad Enter) fires the shutter on the Capture tab, and on the Viewer tab in Exploring
    /// mode. Not while the description editor is open, so typing a description cannot take a photo.
    private func installShutterKey() {
        let returnKeyCodes: Set<UInt16> = [36, 76]
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, returnKeyCodes.contains(event.keyCode), !self.model.editingDescription,
                  event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command]),  // ⌘↩ is the button's own shortcut
                  !self.model.showViewer || self.model.settings.mode == .exploring,  // the viewer too, when exploring
                  let window = event.window, window.title == ViewfinderApp.windowTitle, window.attachedSheet == nil
            else { return event }
            if let text = window.firstResponder as? NSTextView {
                if text.hasMarkedText() { return event }  // an input method is confirming its text
                window.makeFirstResponder(nil)
                return nil
            }
            // A held key repeats; one press is one shot. A press while a shot is still waiting is ignored, like the button.
            if !event.isARepeat, !self.model.awaitingCapture { self.model.shoot() }
            return nil
        }
    }

    private func shouldSwitchTabs(on event: NSEvent) -> Bool {
        let tabKeyCode: UInt16 = 48
        guard event.keyCode == tabKeyCode,
              event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command]),
              model.settings.mode == .exploring,
              !model.editingDescription,
              !model.halfPressed,  // removing the capture tab would lose the half-press button's mouse-up
              let window = event.window, window.title == ViewfinderApp.windowTitle, window.attachedSheet == nil
        else { return false }
        // Mid-composition (e.g. Japanese input), Tab belongs to the input method.
        if let text = window.firstResponder as? NSTextView, text.hasMarkedText() { return false }
        return true
    }

    /// Lets photos finish copying before quitting. After the time limit it quits anyway: anything
    /// unfinished stays in staging and is delivered at the next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.hasUnfinishedDeliveries else { return .terminateNow }
        model.lastMessage = "Finishing photo transfers before quitting…"
        let deadline = Date().addingTimeInterval(300)
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
            guard self?.model.hasUnfinishedDeliveries != true || Date() > deadline else { return }
            timer.invalidate()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        RunLoop.main.add(timer, forMode: .common)  // AppKit waits in a modal run loop mode after .terminateLater
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) { model.shutdown() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Stack menu. Disabled while the app has a stack open, because End stack is the right command then.
struct StackCommands: Commands {
    @ObservedObject var model: CameraModel
    var body: some Commands {
        CommandMenu("Stack") {
            Button("Force Stack Marker") { model.writeForcedMarker() }
                .disabled(model.stackOpen)
        }
    }
}

@main
struct ViewfinderApp: App {
    static let windowTitle = "Macro Capture for Sony"
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup(Self.windowTitle) {
            ContentView(model: delegate.model, settings: delegate.model.settings)
        }
        .commands { StackCommands(model: delegate.model) }
        Settings {
            SettingsView(model: delegate.model, settings: delegate.model.settings)
        }
    }
}


/// The viewer tab: the selected exploring photo large, with a carousel of recent ones below.
struct ViewerView: View {
    @ObservedObject var model: CameraModel
    @ObservedObject var viewer: ViewerModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                PhotoViewRepresentable(image: viewer.large?.image, turns: viewer.large?.turns ?? 0, zoomer: viewer.zoomer)
                if viewer.loading { ProgressView().controlSize(.large) }
                else if viewer.items.isEmpty {
                    Text("No explored photos yet. Take one in Exploring mode.").foregroundColor(.gray)
                } else if let p = viewer.problem {
                    Text(p).foregroundColor(.red).padding()
                }
                if model.editingDescription { DescriptionEditor(model: model) }
            }
            Divider()
            HStack(spacing: 12) {
                Text(viewer.selected?.url.lastPathComponent ?? "").font(.system(.callout, design: .monospaced))
                if viewer.selected?.captured == true { Label("captured", systemImage: "checkmark.circle.fill").foregroundColor(.green) }
                Spacer()
                if settings.mode == .exploring {  // the same condition as the Return key on this tab
                    Button("Shutter") { model.shoot() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(model.state != .connected || model.awaitingCapture || model.editingDescription)
                        .help("Full press (Return or ⌘↩). Presses half-way first.")
                    Divider().frame(height: 16)
                }
                Button { viewer.zoomer.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                    .keyboardShortcut("-", modifiers: .command).help("Zoom out (⌘-)")
                Button { viewer.zoomer.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                    .keyboardShortcut("=", modifiers: .command).help("Zoom in (⌘+)")
                Button("Fit") { viewer.zoomer.fit() }.help("Fit the whole photo in the window")
                Button("100%") { viewer.zoomer.actualSize() }.help("One photo pixel per screen pixel (double-click also toggles this)")
                Divider().frame(height: 16)
                Button("◀") { viewer.step(-1) }.keyboardShortcut(.leftArrow, modifiers: .command)
                    .disabled(model.editingDescription)  // ⌘← and ⌘→ move the insertion point then
                Button("▶") { viewer.step(1) }.keyboardShortcut(.rightArrow, modifiers: .command)
                    .disabled(model.editingDescription)
                DescriptionButton(model: model, settings: settings)
                if settings.destinationPath.isEmpty {
                    Text("No destination folder (Settings, ⌘,)").foregroundColor(.red)
                }
                Button("Capture this photo") { model.captureSelected() }
                    .keyboardShortcut("k", modifiers: .command)
                    .disabled(viewer.selected == nil || model.editingDescription)
                    .help("Copy this photo to the destination folder, with the description (⌘K). The explored copy stays here.")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Carousel(viewer: viewer)
        }
        .background(Color.black)
    }
}

struct Carousel: View {
    @ObservedObject var viewer: ViewerModel
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(viewer.items) { item in
                        ZStack(alignment: .topTrailing) {
                            Group {
                                if let t = item.thumbnail { Image(nsImage: t).resizable().aspectRatio(contentMode: .fit) }
                                else { Color.gray.opacity(0.3) }
                            }
                            .frame(width: 120, height: 80)
                            .background(Color.black)
                            if item.captured {
                                Image(systemName: "checkmark.circle.fill").foregroundColor(.green).padding(3)
                            }
                        }
                        .border(item.id == viewer.selectedID ? Color.orange : Color.clear, width: 3)
                        .id(item.id)
                        .onTapGesture { viewer.select(item.id) }
                        .contextMenu {
                            Button("Delete", role: .destructive) { viewer.delete(item.id) }
                        }
                    }
                }
                .padding(6)
            }
            .frame(height: 96)
            .onChange(of: viewer.selectedID) { id in if let id { proxy.scrollTo(id) } }
            .onAppear { if let id = viewer.selectedID { proxy.scrollTo(id) } }
        }
    }
}

struct PhotoViewRepresentable: NSViewRepresentable {
    let image: CGImage?
    let turns: Int
    let zoomer: PhotoZoomer
    func makeNSView(context: Context) -> PhotoView { let v = PhotoView(frame: .zero); zoomer.view = v; return v }
    func updateNSView(_ v: PhotoView, context: Context) {
        // Only reset zoom when the picture itself changes.
        if context.coordinator.lastImage !== image.map({ $0 as AnyObject }) as AnyObject? {
            context.coordinator.lastImage = image.map { $0 as AnyObject }
            v.setImage(image, quarterTurns: turns)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var lastImage: AnyObject? }
}
