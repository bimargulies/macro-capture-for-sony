import CCameraShim
import CGPhoto2
import CaptureCore
import Foundation

private struct GPhotoError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Sony bodies the Camera Remote SDK does not support (e.g. the A7 III), through libgphoto2 and Sony's older
/// PC Remote protocol. libgphoto2 is not thread-safe per camera, so one worker thread owns the camera: it runs
/// commands between live-view frames, refreshes the settings twice a second and watches the camera's events.
/// No focus magnifier.
final class GPhotoBackend: CameraBackend {
    weak var delegate: CameraBackendDelegate?

    // Touched by connect/disconnect while no worker runs, and otherwise only on the worker thread.
    private var camera: UnsafeMutablePointer<Camera>?
    private var context: OpaquePointer?

    private let lock = NSCondition()
    private var jobs: [() -> Void] = []  // guarded by lock
    private var running = false  // guarded by lock
    private var stopRequested = false  // guarded by lock
    private var workerDone: DispatchSemaphore?  // guarded by lock

    private let modelBox = Locked<String?>(nil)
    private let exposureBox = Locked<[UInt32: UInt64]>([:])
    private let whiteBalanceBox = Locked<WhiteBalance?>(nil)
    private let saveFolderBox = Locked<String?>(nil)

    var modelName: String? { modelBox.value }
    var transferNote: String? { nil }  // both of the camera's capture targets (memory, memory + card) reach the Mac
    var supportsMagnifier: Bool { false }
    var supportsLiveViewDisplayEffect: Bool { false }

    /// In the app bundle, libgphoto2 must load its camera and port drivers from the bundle, not from Homebrew.
    private static let environment: Void = {
        guard let resources = Bundle.main.resourceURL?.appendingPathComponent("libgphoto2"),
              FileManager.default.fileExists(atPath: resources.appendingPathComponent("camlibs").path) else { return }
        setenv("CAMLIBS", resources.appendingPathComponent("camlibs").path, 1)
        setenv("IOLIBS", resources.appendingPathComponent("iolibs").path, 1)
    }()

    // MARK: Connect / disconnect

    func connect() throws {
        _ = Self.environment
        lock.lock()
        let busy = running || workerDone != nil
        lock.unlock()
        if busy { throw GPhotoError("already connected") }

        let ctx = gp_context_new()
        var cam: UnsafeMutablePointer<Camera>?
        do {
            let (model, port) = try Self.findSonyCamera(ctx)
            Log.note("gphoto2: found \(model) at \(port)")
            try check(gp_camera_new(&cam), "camera object")
            try Self.configure(cam, model: model, port: port, ctx)
            try check(gp_camera_init(cam, ctx), "Could not open the camera (is another app using it?)")
            camera = cam
            context = ctx
            modelBox.value = textValue("cameramodel") ?? model
        } catch {
            if let cam { gp_camera_unref(cam) }
            gp_context_unref(ctx)
            throw error
        }
        let done = DispatchSemaphore(value: 0)
        lock.lock()
        running = true
        stopRequested = false
        workerDone = done
        lock.unlock()
        let thread = Thread { [weak self] in
            self?.workerLoop()
            done.signal()
        }
        thread.name = "gphoto2 camera"
        thread.qualityOfService = .userInitiated
        thread.start()
        delegate?.cameraBackend(self, didChange: .connected, message: "Connected")
    }

    func disconnect() {
        lock.lock()
        stopRequested = true
        let done = workerDone
        workerDone = nil
        lock.unlock()
        done?.wait()
        if let camera {
            gp_camera_exit(camera, context)
            gp_camera_unref(camera)
        }
        if let context { gp_context_unref(context) }
        camera = nil
        context = nil
        exposureBox.value = [:]
        whiteBalanceBox.value = nil
    }

    func releaseSDK() {}

    /// The first Sony camera libgphoto2 sees on USB: its model name (as libgphoto2 knows it) and port.
    private static func findSonyCamera(_ ctx: OpaquePointer?) throws -> (String, String) {
        var list: OpaquePointer?
        gp_list_new(&list)
        defer { gp_list_unref(list) }
        let count = gp_camera_autodetect(list, ctx)
        for i in 0..<max(count, 0) {
            var name: UnsafePointer<CChar>?, value: UnsafePointer<CChar>?
            gp_list_get_name(list, i, &name)
            gp_list_get_value(list, i, &value)
            guard let name, let value else { continue }
            let model = String(cString: name), port = String(cString: value)
            if model.hasPrefix("Sony") && port.hasPrefix("usb:") { return (model, port) }
        }
        throw GPhotoError("No camera found. Is it on, set to PC Remote, and not held by another app?")
    }

    private static func configure(_ cam: UnsafeMutablePointer<Camera>?, model: String, port: String, _ ctx: OpaquePointer?) throws {
        var abilitiesList: OpaquePointer?
        gp_abilities_list_new(&abilitiesList)
        defer { gp_abilities_list_free(abilitiesList) }
        gp_abilities_list_load(abilitiesList, ctx)
        let modelIndex = gp_abilities_list_lookup_model(abilitiesList, model)
        guard modelIndex >= 0 else { throw GPhotoError("gphoto2 does not know the \(model)") }
        var abilities = CameraAbilities()
        gp_abilities_list_get_abilities(abilitiesList, modelIndex, &abilities)
        gp_camera_set_abilities(cam, abilities)

        var ports: OpaquePointer?
        gp_port_info_list_new(&ports)
        defer { gp_port_info_list_free(ports) }
        gp_port_info_list_load(ports)
        let portIndex = gp_port_info_list_lookup_path(ports, port)
        guard portIndex >= 0 else { throw GPhotoError("gphoto2 cannot open port \(port)") }
        var info: GPPortInfo?
        gp_port_info_list_get_info(ports, portIndex, &info)
        gp_camera_set_port_info(cam, info)
    }

    // MARK: Worker

    private func workerLoop() {
        var lastProperties: UInt64 = 0, lastEvents: UInt64 = 0
        var failingSince: UInt64?
        var lastHash: UInt64 = 0
        var lostMessage: String?
        refreshProperties()
        while true {
            lock.lock()
            if stopRequested { lock.unlock(); break }
            let batch = jobs
            jobs.removeAll()
            lock.unlock()
            for job in batch { job() }

            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            switch previewFrame(lastHash: &lastHash) {
            case GP_OK:
                failingSince = nil
            case let err:
                if failingSince == nil {
                    failingSince = now
                    Log.note("gphoto2: live view failing: \(Self.text(err))")
                }
                if now - failingSince! > 5_000_000_000 {
                    lostMessage = "Camera disconnected (\(Self.text(err)))"
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            if lostMessage != nil { break }
            if now - lastProperties >= 500_000_000 {
                refreshProperties()
                lastProperties = now
            }
            if now - lastEvents >= 250_000_000 {
                pollEvents()
                lastEvents = now
            }
            Thread.sleep(forTimeInterval: 0.003)
        }
        lock.lock()
        running = false
        let leftover = jobs
        jobs.removeAll()
        lock.unlock()
        for job in leftover { job() }  // they fail fast, so their callers do not wait out a timeout
        if let lostMessage { delegate?.cameraBackend(self, didChange: .disconnected, message: lostMessage) }
    }

    /// Runs `body` on the worker thread and waits for it.
    private func onWorker<T>(timeout: TimeInterval = 10, _ body: @escaping () throws -> T) throws -> T {
        let finished = DispatchSemaphore(value: 0)
        var result: Result<T, Error>?
        lock.lock()
        guard running else { lock.unlock(); throw GPhotoError("The camera is not connected.") }
        jobs.append {
            result = Result { try body() }
            finished.signal()
        }
        lock.unlock()
        guard finished.wait(timeout: .now() + timeout) == .success, let result else {
            throw GPhotoError("The camera did not answer within \(Int(timeout)) s.")
        }
        return try result.get()
    }

    /// Queues work for the worker without waiting (called on the worker itself).
    private func later(_ job: @escaping () -> Void) {
        lock.lock()
        jobs.append(job)
        lock.unlock()
    }

    private func previewFrame(lastHash: inout UInt64) -> Int32 {
        var file: OpaquePointer?
        gp_file_new(&file)
        defer { gp_file_unref(file) }
        let r = gp_camera_capture_preview(camera, file, context)
        guard r == GP_OK else { return r }
        let arrival = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var bytes: UnsafePointer<CChar>?
        var size: UInt = 0
        gp_file_get_data_and_size(file, &bytes, &size)
        guard let bytes, size > 0 else { return GP_OK }
        let raw = UnsafeRawBufferPointer(start: bytes, count: Int(size))
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in raw { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        if hash != lastHash {
            lastHash = hash
            delegate?.cameraBackend(self, didReceiveFrame: Data(raw), arrivalNanos: arrival)
        }
        return GP_OK
    }

    /// Photos taken with the camera's own shutter button arrive as file-added events.
    private func pollEvents() {
        for _ in 0..<5 {
            var type = GP_EVENT_UNKNOWN
            var data: UnsafeMutableRawPointer?
            let r = gp_camera_wait_for_event(camera, 1, &type, &data, context)
            defer { free(data) }
            guard r == GP_OK, type != GP_EVENT_TIMEOUT else { return }
            if type == GP_EVENT_FILE_ADDED, let data {
                let path = data.assumingMemoryBound(to: CameraFilePath.self).pointee
                Log.note("gphoto2: camera added \(Self.folder(path))/\(Self.name(path))")
                download(path)
            }
        }
    }

    // MARK: Settings

    /// The PTP properties behind the exposure readout, with the key `readExposure` reports each under.
    private static let exposureProperties: [(name: String, key: UInt32)] = [
        ("5007", CameraBridgePropFNumber), ("d20d", CameraBridgePropShutterSpeed), ("d21e", CameraBridgePropISO),
        ("5010", CameraBridgePropExposureBias), ("500e", CameraBridgePropExposureProgram),
    ]

    private func refreshProperties() {
        var exposure: [UInt32: UInt64] = [:]
        for (name, key) in Self.exposureProperties {
            guard let v = numericValue(name) else { continue }
            switch key {
            case CameraBridgePropShutterSpeed: exposure[key] = PTPValue.shutter(v)
            case CameraBridgePropExposureBias: exposure[key] = PTPValue.signed16(Int64(v))
            default: exposure[key] = UInt64(max(0, v.rounded()))
            }
        }
        exposureBox.value = exposure
        whiteBalanceBox.value = readWhiteBalanceFromCamera()
    }

    private func readWhiteBalanceFromCamera() -> WhiteBalance? {
        guard let w = widget("5005") else { return nil }
        defer { gp_widget_free(w) }
        guard let current = Self.number(w).flatMap({ UInt16(exactly: $0.rounded()) }) else { return nil }
        var modes: [UInt16] = []
        for i in 0..<max(gp_widget_count_choices(w), 0) {
            var choice: UnsafePointer<CChar>?
            if gp_widget_get_choice(w, i, &choice) == GP_OK, let choice, let ptp = UInt16(String(cString: choice)),
               let mode = PTPWhiteBalance.sdkMode(ptp: ptp) {
                modes.append(mode)
            }
        }
        var wb = WhiteBalance(mode: PTPWhiteBalance.sdkMode(ptp: current) ?? current, modes: modes,
                              modeSettable: !Self.readonly(w), kelvin: 0, kelvinSettable: false,
                              kelvinMin: 0, kelvinMax: 0, kelvinStep: 0)
        if let k = widget("d20f") {
            defer { gp_widget_free(k) }
            var low: Float = 0, high: Float = 0, step: Float = 0
            gp_widget_get_range(k, &low, &high, &step)
            wb.kelvin = Int(Self.number(k) ?? 0)
            wb.kelvinSettable = !Self.readonly(k)
            wb.kelvinMin = Int(low)
            wb.kelvinMax = Int(high)
            wb.kelvinStep = Int(step)
        }
        return wb
    }

    private func widget(_ name: String) -> OpaquePointer? {
        var w: OpaquePointer?
        guard gp_camera_get_single_config(camera, name, &w, context) == GP_OK else { return nil }
        return w
    }

    private func numericValue(_ name: String) -> Double? {
        guard let w = widget(name) else { return nil }
        defer { gp_widget_free(w) }
        return Self.number(w)
    }

    private func textValue(_ name: String) -> String? {
        guard let w = widget(name) else { return nil }
        defer { gp_widget_free(w) }
        var s: UnsafePointer<CChar>?
        guard gp_widget_get_value(w, &s) == GP_OK, let s else { return nil }
        return String(cString: s)
    }

    /// A widget's value as a number: ranges hold a float, menus and text a decimal string, toggles an int.
    private static func number(_ w: OpaquePointer) -> Double? {
        var type = GP_WIDGET_TEXT
        gp_widget_get_type(w, &type)
        switch type {
        case GP_WIDGET_RANGE:
            var f: Float = 0
            return gp_widget_get_value(w, &f) == GP_OK ? Double(f) : nil
        case GP_WIDGET_TOGGLE, GP_WIDGET_DATE:
            var i: Int32 = 0
            return gp_widget_get_value(w, &i) == GP_OK ? Double(i) : nil
        default:
            var s: UnsafePointer<CChar>?
            guard gp_widget_get_value(w, &s) == GP_OK, let s else { return nil }
            return Int64(String(cString: s).trimmingCharacters(in: .whitespaces)).map(Double.init)
        }
    }

    private static func readonly(_ w: OpaquePointer) -> Bool {
        var ro: Int32 = 0
        gp_widget_get_readonly(w, &ro)
        return ro != 0
    }

    /// Sets a widget on the worker: `assign` puts the new value into it.
    private func set(_ name: String, _ assign: (OpaquePointer) -> Int32) throws {
        var w: OpaquePointer?
        try check(gp_camera_get_single_config(camera, name, &w, context), "Reading \(name)")
        defer { gp_widget_free(w) }
        guard let w else { throw GPhotoError("Reading \(name): no widget") }
        try check(assign(w), "Setting \(name)")
        try check(gp_camera_set_single_config(camera, name, w, context), "Setting \(name)")
    }

    func readExposure() -> [UInt32: UInt64] { exposureBox.value }
    func readBattery() -> [UInt32: UInt64] { [:] }
    func readAllProperties() -> [UInt32: UInt64] { [:] }
    func setRawProperty(_ code: UInt32, value: UInt64) throws { throw GPhotoError("Not supported with libgphoto2.") }
    func readWhiteBalance() -> WhiteBalance? { whiteBalanceBox.value }

    func setWhiteBalanceMode(_ mode: UInt16) throws {
        guard let ptp = PTPWhiteBalance.ptpMode(sdk: mode) else {
            throw GPhotoError("This camera cannot be set to \(WhiteBalance.name(mode)) from here.")
        }
        try onWorker {
            try self.set("5005") { w in String(ptp).withCString { gp_widget_set_value(w, $0) } }
            self.whiteBalanceBox.value = self.readWhiteBalanceFromCamera()
        }
    }

    func setColorTemperature(_ kelvin: UInt16) throws {
        try onWorker {
            var value = Float(kelvin)
            try self.set("d20f") { w in gp_widget_set_value(w, &value) }
            self.whiteBalanceBox.value = self.readWhiteBalanceFromCamera()
        }
    }

    // MARK: Shooting

    func setSaveFolder(_ path: String) throws { saveFolderBox.value = path }

    func setHalfPress(_ pressed: Bool) throws {
        try onWorker {
            var value: Int32 = pressed ? 1 : 0
            try self.set("autofocus") { w in gp_widget_set_value(w, &value) }
        }
    }

    /// Returns once the camera has taken the photo (long exposures included); the download follows on the worker.
    func fullPress() throws {
        try onWorker(timeout: 120) {
            var path = CameraFilePath()
            try self.check(gp_camera_capture(self.camera, GP_CAPTURE_IMAGE, &path, self.context), "Capture")
            Log.note("gphoto2: captured \(Self.folder(path))/\(Self.name(path))")
            self.delegate?.cameraBackendDidCapture(self)
            self.later { self.download(path) }
        }
    }

    /// Copies a photo off the camera into the save folder (hidden while partial), then reports it.
    private func download(_ path: CameraFilePath) {
        let folder = Self.folder(path), name = Self.name(path)
        guard let dir = saveFolderBox.value else {
            Log.note("gphoto2: no save folder; \(name) left on the camera")
            return
        }
        var file: OpaquePointer?
        gp_file_new(&file)
        defer { gp_file_unref(file) }
        let r = gp_camera_file_get(camera, folder, name, GP_FILE_TYPE_NORMAL, file, context)
        guard r == GP_OK else {
            Log.note("gphoto2: download of \(name) failed: \(Self.text(r))")
            return
        }
        let target = Self.unusedURL(in: URL(fileURLWithPath: dir, isDirectory: true), name: "SHOT_" + name)
        let partial = target.deletingLastPathComponent().appendingPathComponent("." + target.lastPathComponent + ".part")
        let saved = gp_file_save(file, partial.path)
        guard saved == GP_OK, (try? FileManager.default.moveItem(at: partial, to: target)) != nil else {
            Log.note("gphoto2: saving \(name) failed: \(Self.text(saved))")
            try? FileManager.default.removeItem(at: partial)
            return
        }
        // The camera keeps the photo in its memory until it is fetched; this frees it. The card copy is not touched.
        gp_camera_file_delete(camera, folder, name, context)
        delegate?.cameraBackend(self, didDownloadFile: target.path)
    }

    private static func unusedURL(in dir: URL, name: String) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = dir.appendingPathComponent(name)
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base)-\(n).\(ext)")
            n += 1
        }
        return url
    }

    // MARK: Magnifier (not supported)

    func magnifierRatios() -> [UInt32] { [] }
    func currentMagnifierRatio() -> Int32 { -1 }
    func setMagnifierRatio(_ ratio: UInt32, x: Int32, y: Int32) throws {
        if ratio != 0 { throw GPhotoError("The focus magnifier is not available with this camera.") }
    }

    // MARK: Live View Display Effect (not supported)

    func currentLiveViewDisplayEffectOn() -> Int { -1 }
    func setLiveViewDisplayEffectOn(_ on: Bool) throws {
        throw GPhotoError("The Live View Display Effect is not available with this camera.")
    }

    // MARK: Helpers

    private func check(_ result: Int32, _ what: String) throws {
        if result < GP_OK { throw GPhotoError("\(what): \(Self.text(result))") }
    }

    private static func text(_ result: Int32) -> String {
        String(cString: gp_result_as_string(result))
    }

    private static func name(_ path: CameraFilePath) -> String {
        var p = path
        return withUnsafeBytes(of: &p.name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    private static func folder(_ path: CameraFilePath) -> String {
        var p = path
        return withUnsafeBytes(of: &p.folder) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}
