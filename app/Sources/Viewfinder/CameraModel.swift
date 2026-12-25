import AppKit
import CCameraShim
import CaptureCore
import Foundation

/// A value shared between threads, guarded by a lock.
final class Locked<T> {
    private var stored: T
    private let lock = NSLock()
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
    /// Stores `newValue` and returns the value it replaced, in one step.
    func exchange(_ newValue: T) -> T {
        lock.lock(); defer { lock.unlock() }
        let old = stored
        stored = newValue
        return old
    }
}

/// The shot was not taken because Focus's boost could not be turned off for it.
private struct FocusShotError: LocalizedError {
    let reason: String
    var errorDescription: String? { "Not taken: the lights are still in Focus boost and could not be turned back (\(reason))." }
}

/// A shutter press whose photo has not been delivered yet.
private struct PendingShot {
    let id = UUID()
    var context: ShotContext
    var captured = false
}

/// Owns the camera connection, the shooting controls and the delivery of photos.
final class CameraModel: NSObject, ObservableObject, CameraBackendDelegate {
    @Published var status = "Connecting…"
    @Published var state: CameraBridgeState = .reconnecting  // shown as "not live" until first connect
    @Published var statsLine = ""

    // Shooting
    @Published var halfPressed = false
    @Published var shotsInFlight = 0
    /// A shutter press has been sent but the camera has not yet reported taking the photo.
    @Published var awaitingCapture = false
    @Published var stackOpen = false
    /// Shows the dialog offering to turn off the camera's Long Exposure NR (asked once per launch).
    @Published var offerLongExposureNROff = false
    private var askedAboutLongExposureNR = false
    /// Photos delivered between the current (or last) stack's opening and closing markers; nil before the first stack.
    @Published var stackCount: Int?
    /// Photos taken (or being copied) that have not reached their destination yet. While a stack is open, every one
    /// of them will land in it: markers wait for them.
    @Published var unsavedCount = 0
    /// Begin or End stack was pressed and its marker has not been written yet (it waits for unsaved photos).
    @Published var stackMarkerWaiting = false
    /// Focus: the Adaptalux window has the lighting pods in boost, for a brighter view while focusing.
    /// Each shot ends it before the half-press and starts it again after the capture signal.
    @Published var focusOn = false
    /// A Focus request is on its way to the Adaptalux window.
    @Published var focusBusy = false
    /// Photos whose delivery failed and waits for a retry (e.g. the destination share was not mounted).
    @Published var failedCount = 0
    @Published var lastMessage = "" {
        didSet { if !lastMessage.isEmpty && lastMessage != oldValue { Log.file.write("note: " + lastMessage) } }
    }
    @Published var errorMessage: String? {
        didSet { if let errorMessage, errorMessage != oldValue { Log.file.write("error: " + errorMessage) } }
    }
    /// Crash reports from earlier runs, copied out of macOS's folders at launch; shown until dismissed.
    @Published var collectedCrashReports: [URL] = []
    @Published var lastDelivered: URL?

    /// Which tab is showing: the live viewfinder (false) or the viewer of exploring photos (true).
    @Published var showViewer = CommandLine.arguments.contains("--viewer")
    let viewer: ViewerModel

    /// The text in the open description editor, or nil when it is closed. Copied to the settings only by OK.
    @Published var descriptionDraft: String?
    var editingDescription: Bool { descriptionDraft != nil }

    func editDescription() {
        if descriptionDraft == nil { descriptionDraft = settings.photoDescription }
    }

    /// Closes the description editor, keeping the text (OK) or dropping the changes (Cancel).
    func finishDescription(save: Bool) {
        if save, let text = descriptionDraft { settings.photoDescription = text }
        descriptionDraft = nil
    }

    /// Bottom-line exposure readout: shutter, aperture, ISO, manual meter ("MM -0.7", as the camera shows it), compensation.
    @Published var exposureLine = ""
    /// The camera's battery, re-read every few seconds; nil while unknown or not connected.
    @Published var battery: BatteryText.Reading?

    /// The camera's white balance; nil when not connected or not reported.
    @Published var whiteBalance: WhiteBalance?
    /// What the user just set, shown until the camera reports it or the time runs out. Main thread only.
    private var whiteBalanceWanted: (mode: UInt16, kelvin: Int?, until: Date)?

    // Focus magnifier. Ratio 0 = off, else tenths of a power (47 = x4.7).
    @Published var magnifierRatios: [UInt32] = []
    @Published var magnifierRatio: UInt32 = 0
    /// False for a camera whose focus magnifier cannot be driven (the A7 III through libgphoto2). The live view
    /// then offers an on-screen zoom instead.
    @Published private(set) var supportsMagnifier = true
    /// False for a camera whose Live View Display Effect cannot be driven (e.g. libgphoto2).
    @Published private(set) var supportsLiveViewDisplayEffect = true
    /// On-screen zoom of the live view (1 = fitted), for cameras without a magnifier.
    @Published private(set) var viewZoom: CGFloat = 1
    /// Ratio used when a click turns the magnifier on; the last one chosen.
    private(set) var preferredRatio: UInt32 = 0
    /// Magnifier centre as a fraction of the unrotated full picture (0...1, origin top-left).
    private(set) var magnifierCenter = CGPoint(x: 0.5, y: 0.5)
    private let magQueue = DispatchQueue(label: "camera.magnifier")
    private let magLock = NSLock()
    private var magWanted: (ratio: UInt32, x: Int, y: Int)?

    let settings: AppSettings
    let frameView = FrameView(frame: .zero)
    private let bridge: CameraBackend = AutoCameraBackend()
    private let exiftool = ExifTool.locate()
    private let pipeline: DeliveryPipeline

    // All of this is touched on the main thread only.
    private var pending: [PendingShot] = [] { didSet { refreshUnsaved() } }
    private var failed: [(url: URL, context: ShotContext)] = [] { didSet { refreshUnsaved() } }
    private var lastCameraTime: NaiveTime?
    /// `forced` comes from the Stack menu: it repairs a stack the app no longer knows about, so it leaves `stackOpen` alone.
    private enum MarkerRequest: String { case opening, closing, forced }
    private var markerQueue: [MarkerRequest] = []
    /// True from the opening marker's write to the closing marker's, the span the importer puts in the stack.
    private var countingStack = false
    /// Photos on this Mac still being copied to their destination.
    private var deliveriesInFlight = 0 { didSet { refreshUnsaved() } }
    /// True until the photos left in staging by a previous run have been delivered.
    private var recoveringStaged = false
    private let stagedStore = StagedRecovery(staging: AppFolders.staging)
    private let usesIsolatedDefaults: Bool

    /// Work that quitting would interrupt.
    var hasUnfinishedDeliveries: Bool {
        !pending.isEmpty || deliveriesInFlight > 0 || recoveringStaged || (!markerQueue.isEmpty && failed.isEmpty)
    }

    /// A press with no capture signal after this long did not fire (the camera may have been busy). Lengthened by
    /// the shutter speed at the press (see `ExposureText.captureTimeout`).
    var captureTimeoutSeconds = 8.0
    /// A captured photo that has not arrived after this long is given up on.
    var transferTimeoutSeconds = 180.0

    /// How long to hold the half-press before the full press, for the camera to settle (focus, metering).
    /// With manual focus 1 s is plenty; the true minimum has not been measured.
    var halfPressSettleSeconds = 1.0

    // Stats (touched only on the main thread via onDisplayed).
    private var frames = 0, totalFrames = 0
    private var latencySum = 0.0, latencyMax = 0.0, decodeSum = 0.0
    private var windowStart = DispatchTime.now().uptimeNanoseconds
    private var allLatencies: [Double] = []
    var logToStdout = true

    // Connect/disconnect and shutter work runs on serial queues, never on an SDK callback thread.
    private let ctl = DispatchQueue(label: "camera.control")
    private let shutterQueue = DispatchQueue(label: "camera.shutter")
    private let focusLink = FocusLink()
    private let focusQueue = DispatchQueue(label: "focus.link")
    /// Focus is on as far as the user is concerned, but a shot has turned the boost off until its capture signal.
    /// Read on the shutter queue, so it is locked.
    private let focusSuspended = Locked(false)
    private let focusWanted = Locked(false)  // mirrors focusOn for the shutter queue
    /// Whether this app turned the Live View Display Effect off for Focus (so only that gets restored).
    private let focusEffectOff = Locked(false)
    /// The camera's properties at the last `logPropertyChanges` (shutterQueue only).
    private var propertySnapshot: [UInt32: UInt64] = [:]
    /// Capture signals received, to tell whether one arrived after a given press.
    private let captureCount = Locked(0)
    /// Experiment (shutter test): tap the half-press once before each press's own half-press.
    var tapHalfPressBeforeShot = false
    private let wantConnectedBox = Locked(true)
    fileprivate var wantConnected: Bool {
        get { wantConnectedBox.value }
        set { wantConnectedBox.value = newValue }
    }
    /// True while the camera is connected; safe to read from any queue (unlike `state`, which is main-thread only).
    private let connectedBox = Locked(false)
    private var recovering = false
    /// Set while a teardown after a lost camera is queued: the SDK reports one drop more than once (OnError, then
    /// OnDisconnected), and a second teardown would close the session the first one reopened.
    private let teardownQueued = Locked(false)

    /// `isolatedDefaults`: use a throwaway preferences suite (for `--autotest`).
    init(isolatedDefaults: Bool = false) {
        usesIsolatedDefaults = isolatedDefaults
        if isolatedDefaults {
            let suite = "capture-viewfinder-autotest"
            UserDefaults().removePersistentDomain(forName: suite)
            settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        } else {
            settings = AppSettings()
        }
        pipeline = DeliveryPipeline(exiftool: exiftool, exploringDirectory: AppFolders.exploring)
        viewer = ViewerModel(library: ExploringLibrary(directory: AppFolders.exploring), exiftool: exiftool,
                             defaults: isolatedDefaults ? UserDefaults(suiteName: "capture-viewfinder-autotest")! : .standard)
        super.init()
        lastCameraTime = settings.lastCameraTime
        // Carry on with a stack a previous run left open (its opening marker is already in the destination).
        stackOpen = settings.stackOpen
        countingStack = stackOpen
        stackCount = settings.stackCount
        if stackOpen { Log.note("a stack was left open by the previous run (\(stackCount ?? 0) photo(s) so far); carrying on with it") }
        bridge.delegate = self
        // A click only marks the spot; choosing a magnification then centres on it.
        frameView.onClick = { [weak self] p in self?.magnifierCenter = p }
        frameView.onDoubleClick = { [weak self] p in self?.magnifyForDoubleClick(at: p) }
        frameView.onMagnifiedClick = { [weak self] in self?.toggleMagnifierPower() }
        frameView.onMagnifiedDoubleClick = { [weak self] in self?.setMagnifier(ratio: 0) }
        frameView.onZoomChanged = { [weak self] z in self?.viewZoom = z }
        frameView.onCropPositionChanged = { [weak self] p in self?.settings.cropPosition = p }
        frameView.onDisplayed = { [weak self] latency, decode, size in self?.record(latency, decode, size) }
        try? FileManager.default.createDirectory(at: AppFolders.staging, withIntermediateDirectories: true)
        viewer.reload()
        if exiftool == nil { Log.note("WARNING: ExifTool not found; camera capture times cannot be read (stack markers need them).") }
    }

    var exifToolAvailable: Bool { exiftool != nil }

    // MARK: Connection

    func start() {
        if !usesIsolatedDefaults {  // an autotest leaves new crash reports for the next real run to show
            DispatchQueue.global(qos: .utility).async {
                let copied = Log.collectCrashReports()
                if !copied.isEmpty { DispatchQueue.main.async { self.collectedCrashReports = copied } }
            }
        }
        recoverStagedPhotos()  // lists the folder first, so a new download cannot be mistaken for a leftover
        ctl.async { self.connectLoop() }
        startMagnifierWatch()
        startExposureWatch()
    }

    /// Delivers photos a previous run left in staging, oldest first. Markers wait until this is done.
    /// A photo with no saved context predates the context files and is treated as a capture.
    private func recoverStagedPhotos() {
        guard !usesIsolatedDefaults else { return }  // an autotest must not send real leftovers to its scratch folder
        let store = stagedStore
        let files = store.stagedPhotos()
        let destination = settings.destinationURL
        let description = settings.photoDescription
        let crop = cropChoice
        recoveringStaged = true
        Task {
            store.removeOrphanContexts()
            let contexts = Dictionary(uniqueKeysWithValues: files.map { file in
                (file, store.context(for: file) ?? ShotContext(mode: .capture, destination: destination, description: description,
                                                               crop: crop))
            })
            for dir in Set(contexts.values.compactMap(\.destination) + [destination].compactMap { $0 }) {
                StagedRecovery.removeAbandonedPartials(in: dir)
            }
            for file in await self.pipeline.inCaptureOrder(files) {
                guard let context = contexts[file] else { continue }
                await MainActor.run { self.deliveriesInFlight += 1 }
                await self.performDelivery(file, context, showInViewer: false)
            }
            await MainActor.run {
                self.recoveringStaged = false
                if !files.isEmpty { self.lastMessage = "Recovered \(files.count) photo(s) left from the previous run." }
                self.drainMarkers()
            }
        }
    }

    /// Keeps trying until connected (or shutdown). Runs on `ctl`.
    private func connectLoop() {
        recovering = true
        defer { recovering = false }
        while wantConnected {
            setStatus("Connecting…", .reconnecting)
            do {
                try bridge.connect()
                try? bridge.setSaveFolder(AppFolders.staging.path)
                return  // the Connected state arrives via the delegate
            } catch {
                let msg = error.localizedDescription
                Log.note("CONNECT FAILED: \(msg)")
                setStatus("\(msg) Retrying in 5 s…", .disconnected)
                Thread.sleep(forTimeInterval: 5)
            }
        }
    }

    private func setStatus(_ message: String, _ newState: CameraBridgeState) {
        connectedBox.value = newState == .connected
        DispatchQueue.main.async {
            self.status = message
            self.state = newState
            if newState != .connected { self.statsLine = ""; self.halfPressed = false }
        }
    }

    /// Must run before the process exits so the camera releases its session.
    func shutdown() {
        Log.note("quitting")
        wantConnected = false
        focusLink.close()  // the Adaptalux window ends Focus when the link drops
        if focusEffectOff.value { exposureQueue.sync { try? self.bridge.setLiveViewDisplayEffectOn(true) } }
        if magnifierRatio != 0 { magQueue.sync { try? self.bridge.setMagnifierRatio(0, x: 320, y: 240) } }
        ctl.sync { self.bridge.disconnect(); self.bridge.releaseSDK() }
        printSummary()
        Log.note("—— disconnected, exiting cleanly")
    }

    // MARK: Magnifier

    func zoomIn() { frameView.zoomIn() }
    func zoomOut() { frameView.zoomOut() }
    func zoomToFit() { frameView.setZoom(1) }

    /// Esc: back to the whole picture, from the magnifier or the on-screen zoom.
    func unmagnify() {
        if supportsMagnifier { setMagnifier(ratio: 0) } else { zoomToFit() }
    }

    /// Magnifies at `center` (fractions of the full picture), or turns the magnifier off with ratio 0.
    /// Commands are coalesced: while the camera is busy only the newest request is kept.
    func setMagnifier(ratio: UInt32, center: CGPoint? = nil) {
        guard state == .connected else { return }
        if let center {
            magnifierCenter = CGPoint(x: min(max(center.x, 0), 1), y: min(max(center.y, 0), 1))
        }
        if ratio != 0 { preferredRatio = ratio }
        if ratio != magnifierRatio { Log.file.write("magnifier: \(ratio == 0 ? "off" : String(format: "x%.1f", Double(ratio) / 10))") }
        magnifierRatio = ratio
        frameView.magnified = ratio != 0
        let x = Int((magnifierCenter.x * 639).rounded()), y = Int((magnifierCenter.y * 479).rounded())
        magLock.lock()
        let idle = magWanted == nil
        magWanted = (ratio, x, y)
        magLock.unlock()
        if idle { magQueue.async { self.drainMagnifier() } }
    }

    // Viewfinder click powers, in tenths as the camera reports them.
    private static let lowMagnifierPower = 47
    private static let highMagnifierPower = 93

    /// The power the camera lists closest to `wanted` (the list can differ from one lens or setting to another).
    private func closestMagnifierRatio(to wanted: Int) -> UInt32? {
        magnifierRatios.min { abs(Int($0) - wanted) < abs(Int($1) - wanted) }
    }

    /// Double-click on the viewfinder: magnify there at ×4.7.
    private func magnifyForDoubleClick(at point: CGPoint) {
        guard let ratio = closestMagnifierRatio(to: Self.lowMagnifierPower) else {
            lastMessage = bridge.supportsMagnifier ? "The magnifier is not available yet." : "This camera's focus magnifier cannot be used from here."
            return
        }
        setMagnifier(ratio: ratio, center: point)
    }

    /// Single click while magnified: ×9.3, or back to ×4.7 if already there. Stays on the same spot.
    private func toggleMagnifierPower() {
        guard magnifierRatio != 0,
              let low = closestMagnifierRatio(to: Self.lowMagnifierPower),
              let high = closestMagnifierRatio(to: Self.highMagnifierPower) else { return }
        setMagnifier(ratio: magnifierRatio == high ? low : high)
    }

    private func drainMagnifier() {
        while true {
            magLock.lock()
            let want = magWanted
            magWanted = nil
            magLock.unlock()
            guard let want else { return }
            do { try bridge.setMagnifierRatio(want.ratio, x: Int32(want.x), y: Int32(want.y)) }
            catch { DispatchQueue.main.async { self.lastMessage = "Magnifier: \(error.localizedDescription)" } }
        }
    }

    /// Turn the ratio list and state over after (re)connecting; the camera starts un-magnified.
    private func refreshMagnifier() {
        // The Connected callback arrives while the camera is still settling, so early reads can come back
        // empty; retry for a few seconds.
        magQueue.async {
            var ratios: [UInt32] = []
            for attempt in 0..<(self.bridge.supportsMagnifier ? 15 : 0) {
                ratios = self.bridge.magnifierRatios()
                if !ratios.isEmpty { break }
                Log.note("magnifier ratios not available yet (attempt \(attempt + 1))")
                Thread.sleep(forTimeInterval: 1)
            }
            Log.note("magnifier ratios: \(ratios)")
            DispatchQueue.main.async {
                self.magnifierRatios = ratios
                if !ratios.contains(self.preferredRatio) { self.preferredRatio = ratios.first ?? 0 }
            }
        }
    }

    /// The camera can drop out of magnification by itself (after a reconnect, or around shooting).
    /// The chosen power is the user's intent, so put it back whenever the camera disagrees.
    private func startMagnifierWatch() {
        // Runs on the main thread (where the UI state lives); only the camera read happens on magQueue.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.wantConnected else { return }
            self.magLock.lock(); let busy = self.magWanted != nil; self.magLock.unlock()
            if self.state == .connected && !busy {
                let desired = self.magnifierRatio
                let c = self.magnifierCenter
                self.magQueue.async {
                    let actual = self.bridge.currentMagnifierRatio()
                    guard actual >= 0, UInt32(actual) != desired else { return }
                    self.magLock.lock(); let newer = self.magWanted != nil; self.magLock.unlock()
                    if newer { return }  // the user just changed it; do not fight that
                    Log.note("magnifier: camera at \(actual), wanted \(desired); restoring")
                    try? self.bridge.setMagnifierRatio(desired, x: Int32((c.x * 639).rounded()), y: Int32((c.y * 479).rounded()))
                }
            }
            self.startMagnifierWatch()
        }
    }

    // MARK: Exposure readout

    private let exposureQueue = DispatchQueue(label: "camera.exposure")
    private var exposureLogged = false
    private var whiteBalanceLogged: WhiteBalance?  // exposureQueue only
    private var batteryTicks = 0  // exposureQueue only
    private var batteryLogged: BatteryText.Reading?  // exposureQueue only

    /// Reads the exposure settings twice a second while connected.
    private func startExposureWatch() {
        exposureQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.wantConnected else { return }
            if self.connectedBox.value {
                let raw = self.bridge.readExposure()
                if !self.exposureLogged && !raw.isEmpty {
                    self.exposureLogged = true
                    Log.note("exposure raw: " + raw.map { String(format: "0x%x=0x%llx", $0.key, $0.value) }.sorted().joined(separator: " "))
                }
                let line = Self.format(raw)
                let wb = self.bridge.readWhiteBalance()
                if let wb, wb != self.whiteBalanceLogged {
                    self.whiteBalanceLogged = wb
                    Log.note("white balance: \(wb)")
                }
                // The battery changes slowly: read it on the first tick and then every 10 s (20 ticks).
                var battery: BatteryText.Reading??
                if self.batteryTicks % 20 == 0 {
                    let raw = self.bridge.readBattery()
                    let reading = BatteryText.reading(remain: raw[CameraBridgePropBatteryRemain], level: raw[CameraBridgePropBatteryLevel])
                    if reading != self.batteryLogged {
                        self.batteryLogged = reading
                        Log.note("battery: \(reading?.text ?? "unknown") (raw " + raw.map { String(format: "0x%x=0x%llx", $0.key, $0.value) }.sorted().joined(separator: " ") + ")")
                    }
                    battery = .some(reading)
                }
                self.batteryTicks += 1
                DispatchQueue.main.async {
                    if self.exposureLine != line { self.exposureLine = line }
                    if let battery, self.battery != battery { self.battery = battery }
                    self.showWhiteBalance(wb)
                }
            } else {
                self.batteryTicks = 0
                DispatchQueue.main.async {
                    if !self.exposureLine.isEmpty { self.exposureLine = "" }
                    if self.battery != nil { self.battery = nil }
                    self.whiteBalanceWanted = nil
                    self.showWhiteBalance(nil)
                }
            }
            self.startExposureWatch()
        }
    }

    private static func format(_ raw: [UInt32: UInt64]) -> String {
        func val(_ code: UInt32) -> UInt64? { raw[code] }
        var parts: [String] = []
        if let v = val(CameraBridgePropShutterSpeed), let t = ExposureText.shutter(v) { parts.append(t) }
        if let v = val(CameraBridgePropFNumber), let t = ExposureText.aperture(v) { parts.append(t) }
        if let v = val(CameraBridgePropISO), let t = ExposureText.iso(v) { parts.append(t) }
        // Only in M, where the camera shows it too. 1 = CrExposure_M_Manual.
        if val(CameraBridgePropExposureProgram) == 1, let v = val(CameraBridgePropMeteredManual) {
            let ev = ExposureText.ev(v)
            parts.append("MM " + (ev == "0.0" ? "±0.0" : ev))
        }
        if let v = val(CameraBridgePropExposureBias) { parts.append("comp " + ExposureText.ev(v)) }
        return parts.joined(separator: "   ")
    }

    // MARK: White balance

    private func showWhiteBalance(_ reported: WhiteBalance?) {
        if let wanted = whiteBalanceWanted, let reported, Date() < wanted.until {
            let arrived = reported.mode == wanted.mode && (wanted.kelvin == nil || reported.kelvin == wanted.kelvin)
            if !arrived { return }  // the camera has not caught up yet
        }
        whiteBalanceWanted = nil
        if whiteBalance != reported { whiteBalance = reported }
    }

    func setWhiteBalance(mode: UInt16) {
        guard state == .connected, var wb = whiteBalance, wb.modeSettable, mode != wb.mode else { return }
        wb.mode = mode
        sendWhiteBalance(wb, kelvin: nil) {
            try self.bridge.setWhiteBalanceMode(mode)
        }
    }

    func setWhiteBalance(kelvin: Int) {
        guard state == .connected, var wb = whiteBalance, wb.canChangeKelvin, let value = UInt16(exactly: kelvin) else { return }
        wb.kelvin = kelvin
        sendWhiteBalance(wb, kelvin: kelvin) {
            try self.bridge.setColorTemperature(value)
        }
    }

    /// Shows the new setting at once, then sends it. On failure the next read shows what the camera really has.
    private func sendWhiteBalance(_ new: WhiteBalance, kelvin: Int?, send: @escaping () throws -> Void) {
        whiteBalance = new
        whiteBalanceWanted = (new.mode, kelvin, Date().addingTimeInterval(2))
        exposureQueue.async {
            do { try send() } catch {
                DispatchQueue.main.async {
                    self.whiteBalanceWanted = nil
                    self.lastMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: Shutter

    /// The crop a photo taken now gets in its sidecar: the 4x5 frame while it is showing, else the camera's own.
    private var cropChoice: CropChoice { settings.showCropGuide ? .fourByFive(settings.cropPosition) : .camera }

    /// Hold (true) or release (false) the half-press, like the physical button.
    func setHalfPress(_ pressed: Bool) {
        guard state == .connected, pressed != halfPressed else { return }
        halfPressed = pressed
        shutterQueue.async {
            do { try self.bridge.setHalfPress(pressed) }
            catch { DispatchQueue.main.async { self.halfPressed = false; self.errorMessage = error.localizedDescription } }
        }
    }

    /// Full press. If the half-press is not already held, holds it briefly first (the camera
    /// will not fire on a full press alone).
    func shoot() {
        guard state == .connected else { errorMessage = "The camera is not connected."; return }
        if settings.mode == .capture && settings.destinationURL == nil {
            errorMessage = "Capture mode needs a destination folder. Choose one in Settings (⌘,)."
            return
        }
        // One press at a time until the camera reports the photo: otherwise a capture signal could not be
        // matched to the shot (and its description) it belongs to.
        if pending.contains(where: { !$0.captured }) {
            errorMessage = "The previous shot has not been taken yet."
            return
        }
        let ctx = ShotContext(mode: settings.mode, destination: settings.destinationURL,
                              description: settings.photoDescription, crop: cropChoice, macTime: .local())
        let shot = PendingShot(context: ctx)
        Log.file.write("shutter pressed (\(ctx.mode.rawValue)\(halfPressed ? ", half-press held" : ""))")
        pending.append(shot)
        updatePendingState()
        let alreadyHeld = halfPressed
        let settle = halfPressSettleSeconds
        let tap = tapHalfPressBeforeShot
        shutterQueue.async {
            do {
                try self.suspendFocusForShot()
                self.logPropertyChanges("before half-press")
                if tap && !alreadyHeld {
                    try self.bridge.setHalfPress(true)
                    Thread.sleep(forTimeInterval: 0.3)
                    try self.bridge.setHalfPress(false)
                    Thread.sleep(forTimeInterval: 0.5)
                    self.logPropertyChanges("after tap")
                }
                if !alreadyHeld {
                    try self.bridge.setHalfPress(true)
                    Thread.sleep(forTimeInterval: settle)
                    self.logPropertyChanges("after half-press")
                }
                let capturesBefore = self.captureCount.value
                try self.bridge.fullPress()
                self.logPropertyChanges("after full press")
                if !alreadyHeld {
                    Thread.sleep(forTimeInterval: 0.3)
                    try self.bridge.setHalfPress(false)
                    self.logPropertyChanges("after release")
                    // With Long Exposure NR on, the A7R V ignores every other press after a long exposure: it takes
                    // the half and full press, then drops back to idle without exposing. A press after that always
                    // works, so press once more.
                    Thread.sleep(forTimeInterval: 1)
                    if self.captureCount.value == capturesBefore && self.cameraLooksIdle() {
                        Log.file.write("the camera ignored the press (idle again, no photo); pressing again")
                        try self.bridge.setHalfPress(true)
                        Thread.sleep(forTimeInterval: settle)
                        try self.bridge.fullPress()
                        Thread.sleep(forTimeInterval: 0.3)
                        try self.bridge.setHalfPress(false)
                        self.logPropertyChanges("after second press")
                    }
                }
                // The commands were accepted; now the camera must confirm that it took the photo, which takes at
                // least as long as the exposure.
                let speed = self.bridge.readExposure()[CameraBridgePropShutterSpeed]
                let timeout = ExposureText.captureTimeout(shutter: speed, base: self.captureTimeoutSeconds)
                if timeout > self.captureTimeoutSeconds {
                    Log.file.write("waiting up to \(Int(timeout)) s for the capture signal (shutter "
                        + "\(speed.flatMap(ExposureText.shutter) ?? "unknown"))")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                    self.expire(shot.id, ifCaptured: false,
                                message: "The camera did not take the photo (no capture signal within \(Int(timeout)) s). It may have been busy; try again.")
                }
            } catch {
                try? self.bridge.setHalfPress(false)
                DispatchQueue.main.async {
                    self.remove(shot.id)
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: Focus (Adaptalux lighting boost)

    /// The Focus button: asks the Adaptalux window to boost the pods, or to undo that.
    func toggleFocus() {
        guard !focusBusy, !awaitingCapture else { return }  // never change the lighting during an exposure
        let want = !focusOn
        if !want && focusSuspended.exchange(false) {  // a shot already has the boost off
            setFocus(false)
            return
        }
        focusBusy = true
        focusQueue.async {
            let result = Result { try self.focusLink.request(focus: want) }
            DispatchQueue.main.async {
                self.focusBusy = false
                self.showFocusResult(result, wanted: want)
            }
        }
    }

    private func setFocus(_ on: Bool) {
        focusOn = on
        focusWanted.value = on
        syncFocusLiveViewEffect()
    }

    /// With the setting on, Focus also turns the live view's reflection of the exposure settings off — a brighter
    /// preview for low-light focusing — and back on when Focus is off. Only what this app turned off gets
    /// restored: a setting the user made in the camera stays as it was. Re-runnable; safe from any thread.
    func syncFocusLiveViewEffect() {
        exposureQueue.async {
            let wantOff = self.settings.focusButtonBrightensLiveView && self.bridge.supportsLiveViewDisplayEffect
                && self.connectedBox.value && self.focusWanted.value && !self.focusSuspended.value
            let current = self.bridge.currentLiveViewDisplayEffectOn()
            if wantOff {
                guard !self.focusEffectOff.value, current == 1 else { return }
                do {
                    try self.bridge.setLiveViewDisplayEffectOn(false)
                    self.focusEffectOff.value = true
                } catch {
                    DispatchQueue.main.async { self.lastMessage = "Live View Display Effect: \(error.localizedDescription)" }
                }
            } else {
                guard self.focusEffectOff.value else { return }
                guard current == 0 else {
                    // The camera no longer reports it off; nothing of ours to restore.
                    if current != -1 { self.focusEffectOff.value = false }
                    return
                }
                do {
                    try self.bridge.setLiveViewDisplayEffectOn(true)
                    self.focusEffectOff.value = false
                } catch {
                    // Leave the flag set so the next sync retries the restore.
                    DispatchQueue.main.async { self.lastMessage = "Live View Display Effect: \(error.localizedDescription)" }
                }
            }
        }
    }

    private func showFocusResult(_ result: Result<FocusReply, Error>, wanted: Bool) {
        switch result {
        case .success(let reply):
            setFocus(reply.focus)
            if reply.ok { lastMessage = "Focus \(wanted ? "on" : "off"): \(reply.message)" }
            else { errorMessage = "Focus: \(reply.message)" }
        case .failure(let error):
            if !wanted { setFocus(false) }  // the window ends Focus by itself when the link is gone
            errorMessage = "\(error)"
        }
    }

    /// Shutter queue, before the half-press: the exposure gets the user's own lighting, not Focus's boost.
    /// Throws (and the shot is not taken) if the window cannot confirm the boost is off.
    private func suspendFocusForShot() throws {
        guard focusWanted.value, !focusSuspended.value else { return }
        let reply: FocusReply
        // On the Focus queue, behind any "back on" from the previous shot, so the two cannot cross.
        do { reply = try focusQueue.sync { try focusLink.request(focus: false) } } catch {
            throw FocusShotError(reason: "\(error)")
        }
        guard reply.ok else { throw FocusShotError(reason: reply.message) }
        focusSuspended.value = true
        Log.file.write("focus off for the shot: \(reply.message)")
        syncFocusLiveViewEffect()
    }

    /// Main thread, once no shot awaits its capture signal (the exposure is over, or the shot failed).
    private func resumeFocusAfterShot() {
        guard focusOn else { return }
        focusQueue.async {
            let result = Result { try self.focusLink.request(focus: true) }
            DispatchQueue.main.async {
                if case .success(let reply) = result { Log.file.write("focus back on after the shot: \(reply.message)") }
                // A shot started meanwhile would have found Focus already off; the user sees any failure.
                if case .success(let reply) = result, reply.ok { self.setFocus(reply.focus); return }
                self.showFocusResult(result, wanted: true)
                self.setFocus(false)
            }
        }
    }

    // MARK: Long Exposure NR

    /// SDK property code for Long Exposure NR: 1 off, 2 on.
    private static let longExposureNRCode: UInt32 = 0x1f4

    /// With Long Exposure NR on, the A7R V ignores every other remote press after a long exposure (the app presses
    /// again when it sees that) and each long exposure takes twice as long. Offers to turn it off, once per launch.
    private func checkLongExposureNR() {
        guard !usesIsolatedDefaults else { return }  // a hardware test must not stop for a dialog
        ctl.asyncAfter(deadline: .now() + 1) {
            guard self.bridge.readAllProperties()[Self.longExposureNRCode] == 2 else { return }
            DispatchQueue.main.async {
                guard !self.askedAboutLongExposureNR else { return }
                self.askedAboutLongExposureNR = true
                Log.note("Long Exposure NR is on; asking whether to turn it off")
                self.offerLongExposureNROff = true
            }
        }
    }

    func turnOffLongExposureNR() {
        shutterQueue.async {
            var problem: String?
            do {
                try self.bridge.setRawProperty(Self.longExposureNRCode, value: 1)
                Thread.sleep(forTimeInterval: 1)  // the camera takes a moment to report the new value
                let now = self.bridge.readAllProperties()[Self.longExposureNRCode]
                if now != 1 { problem = "The camera did not turn Long Exposure NR off (it reports \(now.map { String($0) } ?? "nothing")). Turn it off in the camera's menu." }
            } catch {
                problem = "Could not turn Long Exposure NR off: \(error.localizedDescription)"
            }
            DispatchQueue.main.async {
                if let problem { self.errorMessage = problem } else { self.lastMessage = "Turned off Long Exposure NR on the camera." }
            }
        }
    }

    /// True when the camera is back at rest: Camera Settings can be saved again (0x72a = 1) and exposure
    /// compensation is no longer locked (its enable flag is 1). While it exposes, both stay locked.
    /// Unknown (e.g. libgphoto2) counts as not idle. shutterQueue only.
    private func cameraLooksIdle() -> Bool {
        let props = bridge.readAllProperties()
        return props[0x72a] == 1 && props[0x101 + CameraBridgeEnableFlagKey] == 1
    }

    /// For experiments (shutter test): read or set one camera property by SDK code. Blocking; not on the main thread
    /// for long, as the camera answers quickly.
    func cameraProperty(_ code: UInt32) -> UInt64? { bridge.readAllProperties()[code] }
    func setCameraProperty(_ code: UInt32, value: UInt64) throws { try bridge.setRawProperty(code, value: value) }

    /// Diagnosing presses the camera ignores: logs which camera properties changed since the last call (codes in hex,
    /// as in the SDK's CrDeviceProperty.h; code + 0x10000000 is that property's enable flag). shutterQueue only.
    private func logPropertyChanges(_ label: String) {
        let now = bridge.readAllProperties()
        guard !now.isEmpty else { return }
        defer { propertySnapshot = now }
        guard !propertySnapshot.isEmpty else {
            // Settings that bear on long exposures: Auto Review (0x1dc, 0 = off) and Long Exposure NR (0x1f4, 1 off, 2 on).
            let review = now[0x1dc].map { String($0, radix: 16) } ?? "-", nr = now[0x1f4].map { String($0, radix: 16) } ?? "-"
            Log.file.write("props \(label): \(now.count) values; AutoReview=\(review) LongExposureNR=\(nr)")
            return
        }
        let changed = Set(now.keys).union(propertySnapshot.keys).filter { now[$0] != propertySnapshot[$0] }.sorted()
        let text = changed.map { code in
            func v(_ x: UInt64?) -> String { x.map { String($0, radix: 16) } ?? "-" }
            return String(format: "%x", code) + "=" + v(propertySnapshot[code]) + "→" + v(now[code])
        }
        Log.file.write("props \(label): " + (text.isEmpty ? "no change" : text.joined(separator: " ")))
    }

    private func refreshUnsaved() {
        let count = pending.count + deliveriesInFlight + failed.count
        if unsavedCount != count { unsavedCount = count }
        if failedCount != failed.count { failedCount = failed.count }
    }

    private func updatePendingState() {
        shotsInFlight = pending.count
        awaitingCapture = pending.contains { !$0.captured }
        if !awaitingCapture && focusSuspended.exchange(false) { resumeFocusAfterShot() }
    }

    private func remove(_ id: UUID) {
        pending.removeAll { $0.id == id }
        updatePendingState()
        drainMarkers()
    }

    /// Gives up on a shot that is still in the same state (not captured / captured but not delivered).
    private func expire(_ id: UUID, ifCaptured captured: Bool, message: String) {
        guard let shot = pending.first(where: { $0.id == id }), shot.captured == captured else { return }
        if !captured { shutterQueue.async { self.logPropertyChanges("at capture timeout") } }
        remove(id)
        errorMessage = message
    }

    // MARK: Stacks

    /// Start or stop a focus stack by writing a black marker photo into the destination.
    func toggleStack() {
        guard settings.mode == .capture, settings.destinationURL != nil else {
            errorMessage = "Stacks are marked in capture mode, with a destination folder set."
            return
        }
        guard lastCameraTime != nil else {
            errorMessage = "Take one photo first: a marker is stamped just after the previous photo's own time, so it sorts correctly whatever the camera's clock says."
            return
        }
        // One press at a time: a second press while the marker waits would make an empty stack.
        // Pressed again then, it only retries failed deliveries, which the marker is waiting for.
        guard !stackMarkerWaiting else {
            retryFailed()
            return
        }
        markerQueue.append(stackOpen ? .closing : .opening)
        if !stackOpen { stackCount = 0 }
        stackOpen.toggle()
        stackMarkerWaiting = true
        retryFailed()
        drainMarkers()
    }

    /// Writes one marker without changing the app's stack state, to bring the importer back in step with the app
    /// (e.g. a stack left open by a run from before the app remembered open stacks, or a marker deleted by hand).
    /// The importer pairs markers, so this flips whatever state it is in.
    func writeForcedMarker() {
        guard settings.destinationURL != nil else {
            errorMessage = "A marker needs a destination folder. Choose one in Settings (⌘,)."
            return
        }
        guard lastCameraTime != nil else {
            errorMessage = "Take one photo first: a marker is stamped just after the previous photo's own time."
            return
        }
        markerQueue.append(.forced)
        retryFailed()
        drainMarkers()
    }

    /// Markers wait until every photo still in flight has been delivered: the importer closes a
    /// stack at the closing marker, so a photo arriving after it would end up outside the stack.
    /// That includes photos still copying to the destination and captures whose delivery failed.
    private func drainMarkers() {
        guard pending.isEmpty, deliveriesInFlight == 0, !recoveringStaged,
              !failed.contains(where: { $0.context.mode == .capture }),
              !markerQueue.isEmpty, let dir = settings.destinationURL, let last = lastCameraTime else { return }
        let request = markerQueue.removeFirst()
        // 1 ms after the previous photo or marker: sorts right after it, before whatever comes next.
        let t = last.advanced(by: 0.001)
        lastCameraTime = t
        settings.lastCameraTime = t
        Task {
            do {
                let url = try await self.pipeline.deliverMarker(at: t, into: dir)
                await MainActor.run {
                    self.lastMessage = "Wrote \(request.rawValue) marker \(url.lastPathComponent)"
                    switch request {
                    case .opening:
                        self.countingStack = true
                        self.settings.stackOpen = true
                        self.settings.stackCount = 0
                    case .closing:
                        self.countingStack = false
                        self.settings.stackOpen = false
                    case .forced: break
                    }
                    if request != .forced { self.stackMarkerWaiting = false }
                    self.drainMarkers()
                }
            } catch {
                await MainActor.run {
                    if request != .forced { self.stackOpen = request == .closing }  // it did not happen
                    if request == .opening { self.stackCount = nil }
                    if request != .forced { self.stackMarkerWaiting = false }
                    self.lastCameraTime = self.settings.lastCameraTime  // the time slot was not used
                    self.errorMessage = "\(error)"
                    self.drainMarkers()
                }
            }
        }
    }

    // MARK: CameraBackendDelegate (camera thread)

    func cameraBackend(_ bridge: CameraBackend, didReceiveFrame jpeg: Data, arrivalNanos: UInt64) {
        frameView.submit(jpeg: jpeg, arrivalNanos: arrivalNanos)
    }

    func cameraBackend(_ bridge: CameraBackend, didChange newState: CameraBridgeState, message: String) {
        Log.note("STATE: \(newState.rawValue) \(message)")
        let text = newState == .connected ? "Connected: \(bridge.modelName ?? "camera")" : message
        setStatus(text, newState)
        if newState == .connected {
            ctl.async { try? bridge.setSaveFolder(AppFolders.staging.path) }  // reapply after an SDK reconnect
            refreshMagnifier()
            let magnifier = bridge.supportsMagnifier
            let liveViewEffect = bridge.supportsLiveViewDisplayEffect
            DispatchQueue.main.async {
                self.supportsMagnifier = magnifier
                self.frameView.magnifierAvailable = magnifier
                self.supportsLiveViewDisplayEffect = liveViewEffect
                self.syncFocusLiveViewEffect()
            }
            if let note = bridge.transferNote { DispatchQueue.main.async { self.lastMessage = note } }
            checkLongExposureNR()
        }
        if newState == .disconnected {
            // The camera dropped (the SDK's own reconnect is off) or the SDK gave up: tear down and start our own
            // retry loop.
            guard !teardownQueued.exchange(true) else { return }
            ctl.async {
                guard self.wantConnected, !self.recovering else { self.teardownQueued.value = false; return }
                Thread.sleep(forTimeInterval: 2)
                self.bridge.disconnect()
                self.teardownQueued.value = false  // the old session is gone; later reports are about a new one
                self.connectLoop()
            }
        }
    }

    func cameraBackendDidCapture(_ bridge: CameraBackend) {
        Log.file.write("capture signal")
        captureCount.value += 1
        shutterQueue.async { self.logPropertyChanges("at capture signal") }
        DispatchQueue.main.async {
            if let i = self.pending.firstIndex(where: { !$0.captured }) {
                self.pending[i].captured = true
                self.pending[i].context.macTime = .local()  // when the exposure happened, for clock learning
                let id = self.pending[i].id
                DispatchQueue.main.asyncAfter(deadline: .now() + self.transferTimeoutSeconds) {
                    self.expire(id, ifCaptured: true,
                                message: "A photo was taken but never arrived on this Mac (no transfer after \(Int(self.transferTimeoutSeconds)) s). It should still be on the camera's card.")
                }
            }
            self.updatePendingState()
            self.lastMessage = "Captured; transferring…"
        }
    }

    func cameraBackend(_ bridge: CameraBackend, didDownloadFile path: String) {
        DispatchQueue.main.async { self.handleDownload(URL(fileURLWithPath: path)) }
    }

    // MARK: Delivery (main thread)

    private func handleDownload(_ staged: URL) {
        // Photos arrive in the order they were shot; use what was decided at the shutter press.
        let ctx: ShotContext
        let firedFromApp = !pending.isEmpty
        if firedFromApp { ctx = pending.removeFirst().context }
        else {
            ctx = ShotContext(mode: settings.mode, destination: settings.destinationURL, description: settings.photoDescription,
                              crop: cropChoice)
        }
        updatePendingState()
        stagedStore.remember(ctx, for: staged)
        deliver(staged, ctx, showInViewer: firedFromApp && ctx.mode == .exploring)
    }

    /// `showInViewer` flips to the viewer tab when the photo lands. Not while the half-press is held:
    /// removing the capture tab would lose the button's mouse-up and leave the camera half-pressed.
    private func deliver(_ staged: URL, _ ctx: ShotContext, showInViewer: Bool = false) {
        deliveriesInFlight += 1
        Task { await self.performDelivery(staged, ctx, showInViewer: showInViewer) }
    }

    /// The caller has already counted this delivery in `deliveriesInFlight`.
    private func performDelivery(_ staged: URL, _ ctx: ShotContext, showInViewer: Bool) async {
            do {
                let result = try await self.pipeline.deliver(staged: staged, context: ctx)
                await MainActor.run {
                    self.deliveriesInFlight -= 1
                    self.stagedStore.forget(staged)
                    if let cam = result.cameraTime, self.lastCameraTime == nil || cam > self.lastCameraTime! {
                        self.lastCameraTime = cam
                        self.settings.lastCameraTime = cam
                    }
                    if let warning = result.warning { self.errorMessage = warning }
                    self.lastDelivered = result.url
                    if self.countingStack && result.mode == .capture {
                        self.stackCount = (self.stackCount ?? 0) + 1
                        self.settings.stackCount = self.stackCount
                    }
                    if result.mode == .exploring { self.viewer.reload(selecting: result.url.lastPathComponent) }
                    if showInViewer && !self.halfPressed { self.showViewer = true }
                    self.lastMessage = (result.mode == .capture ? "Saved " : "Explored ") + result.url.lastPathComponent
                    self.drainMarkers()
                    self.retryFailed()
                }
            } catch let error as DeliveryError {
                if case .notRaw = error {
                    // Retrying would fail the same way, so the file is left in staging and not retried.
                    await MainActor.run {
                        self.deliveriesInFlight -= 1
                        self.stagedStore.forget(staged)
                        self.errorMessage = "\(error) The file was left in \(AppFolders.staging.path)."
                        self.drainMarkers()
                    }
                    return
                }
                await recordFailure(error, staged, ctx)
            } catch {
                await recordFailure(error, staged, ctx)
            }
    }

    /// A delivery that failed for a reason that may pass (e.g. the destination drive was not mounted): retry later.
    private func recordFailure(_ error: Error, _ staged: URL, _ ctx: ShotContext) async {
        await MainActor.run {
            self.deliveriesInFlight -= 1
            self.failed.append((staged, ctx))
            self.errorMessage = "\(error) The photo is kept in \(AppFolders.staging.path) and will be retried."
            self.drainMarkers()
        }
    }

    /// Retry photos whose delivery failed (e.g. the destination drive was not mounted).
    func retryFailed() {
        let items = failed
        failed.removeAll()
        for item in items {
            var context = item.context
            // A recovered photo may have had no destination yet; use the one chosen since.
            if context.mode == .capture && context.destination == nil { context.destination = settings.destinationURL }
            deliver(item.url, context)
        }
    }

    /// Copies the photo selected in the viewer to the destination folder, as a capture (with the description).
    func captureSelected() {
        guard let item = viewer.selected else { return }
        guard let dir = settings.destinationURL else {
            errorMessage = "Choose a destination folder first (Settings, ⌘,)."
            return
        }
        let description = settings.photoDescription
        let crop = cropChoice
        Task {
            do {
                let result = try await pipeline.promote(exploring: item.url, description: description, crop: crop, into: dir)
                await MainActor.run {
                    self.viewer.markCaptured(item.id)
                    if let w = result.warning { self.errorMessage = w }
                    self.lastMessage = "Saved \(result.url.lastPathComponent) (from \(item.url.lastPathComponent))"
                }
            } catch {
                await MainActor.run { self.errorMessage = "\(error)" }
            }
        }
    }

    // MARK: Stats (main thread)

    private func record(_ latency: Double, _ decode: Double, _ size: CGSize) {
        frames += 1; totalFrames += 1
        latencySum += latency; latencyMax = max(latencyMax, latency); decodeSum += decode
        allLatencies.append(latency)
        let now = DispatchTime.now().uptimeNanoseconds
        let dt = Double(now - windowStart) / 1e9
        if dt >= 1.0 {
            let line = String(format: "%.0fx%.0f  %.1f fps  fetch→screen avg %.1f ms (max %.1f)  decode avg %.1f ms  dropped %d",
                              size.width, size.height, Double(frames) / dt, latencySum / Double(frames),
                              latencyMax, decodeSum / Double(frames), frameView.droppedFrames)
            statsLine = line
            if logToStdout { print(line) }
            frames = 0; latencySum = 0; latencyMax = 0; decodeSum = 0; windowStart = now
        }
    }

    private func printSummary() {
        guard !allLatencies.isEmpty else { Log.note("SUMMARY: no frames displayed"); return }
        let s = allLatencies.sorted()
        func p(_ q: Double) -> Double { s[min(s.count - 1, Int(q * Double(s.count)))] }
        Log.note(String(format: "SUMMARY: %d frames shown, fetch→screen median %.1f ms, p95 %.1f ms, max %.1f ms, dropped %d",
                     totalFrames, p(0.5), p(0.95), s.last!, frameView.droppedFrames))
    }
}
