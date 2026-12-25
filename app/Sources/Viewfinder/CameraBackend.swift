import CCameraShim
import CaptureCore
import Foundation
import IOKit

/// What `CameraModel` needs from a camera library. Values use the Sony SDK's encodings whichever library is behind it.
protocol CameraBackend: AnyObject {
    var delegate: CameraBackendDelegate? { get set }
    var modelName: String? { get }
    /// Set after connecting if the backend had to change a camera setting so photos reach the Mac.
    var transferNote: String? { get }
    /// False when the focus magnifier cannot be driven at all (so there is no point waiting for its ratios).
    var supportsMagnifier: Bool { get }
    /// False when the Live View Display Effect cannot be driven at all (e.g. libgphoto2).
    var supportsLiveViewDisplayEffect: Bool { get }
    /// 1 = ON, 0 = OFF, -1 = could not be read.
    func currentLiveViewDisplayEffectOn() -> Int
    /// `on` true = the live view reflects the shooting settings; false = a bright preview.
    func setLiveViewDisplayEffectOn(_ on: Bool) throws

    /// Blocking: finds the camera, connects and starts live view. Call from a background queue.
    func connect() throws
    /// Safe to call more than once. Must be called before the process exits.
    func disconnect()
    func setSaveFolder(_ path: String) throws
    func setHalfPress(_ pressed: Bool) throws
    /// Full press. The camera reports the capture, then the photo arrives in the save folder.
    func fullPress() throws
    func magnifierRatios() -> [UInt32]
    /// 0 = off, -1 = could not be read.
    func currentMagnifierRatio() -> Int32
    func setMagnifierRatio(_ ratio: UInt32, x: Int32, y: Int32) throws
    /// Keyed by the `CameraBridgeProp…` codes; missing properties are absent. Empty if not connected.
    func readExposure() -> [UInt32: UInt64]
    /// Keyed by `CameraBridgePropBatteryRemain` and `CameraBridgePropBatteryLevel`; empty if not connected or where
    /// the backend cannot read them.
    func readBattery() -> [UInt32: UInt64]
    /// Every property the camera reports, for diagnosing the shutter (see `CameraBridge.readAllProperties`).
    /// Empty where the backend cannot list them.
    func readAllProperties() -> [UInt32: UInt64]
    /// Sets any property by SDK code, for experiments. Throws where the backend cannot.
    func setRawProperty(_ code: UInt32, value: UInt64) throws
    func readWhiteBalance() -> WhiteBalance?
    func setWhiteBalanceMode(_ mode: UInt16) throws
    func setColorTemperature(_ kelvin: UInt16) throws
    /// Once, at process exit, after `disconnect`.
    func releaseSDK()
}

/// The backend's events, on its own threads.
protocol CameraBackendDelegate: AnyObject {
    func cameraBackend(_ backend: CameraBackend, didReceiveFrame jpeg: Data, arrivalNanos: UInt64)
    func cameraBackend(_ backend: CameraBackend, didChange state: CameraBridgeState, message: String)
    func cameraBackendDidCapture(_ backend: CameraBackend)
    func cameraBackend(_ backend: CameraBackend, didDownloadFile path: String)
}

// MARK: Sony SDK

/// The Camera Remote SDK, through the Objective-C++ shim.
final class SonySDKBackend: NSObject, CameraBackend, CameraBridgeDelegate {
    weak var delegate: CameraBackendDelegate?
    private let bridge = CameraBridge()

    override init() {
        super.init()
        bridge.delegate = self
    }

    var modelName: String? { bridge.modelName }
    var transferNote: String? { bridge.transferNote }
    var supportsMagnifier: Bool { true }
    var supportsLiveViewDisplayEffect: Bool { true }
    func currentLiveViewDisplayEffectOn() -> Int { Int(bridge.liveViewDisplayEffectOn()) }
    func setLiveViewDisplayEffectOn(_ on: Bool) throws { try bridge.setLiveViewDisplayEffectOn(on) }

    func connect() throws { try bridge.connect() }
    func disconnect() { bridge.disconnect() }
    func setSaveFolder(_ path: String) throws { try bridge.setSaveFolder(path) }
    func setHalfPress(_ pressed: Bool) throws { try bridge.setHalfPress(pressed) }
    func fullPress() throws { try bridge.fullPress() }
    func magnifierRatios() -> [UInt32] { bridge.magnifierRatios().map(\.uint32Value) }
    func currentMagnifierRatio() -> Int32 { bridge.currentMagnifierRatio() }
    func setMagnifierRatio(_ ratio: UInt32, x: Int32, y: Int32) throws { try bridge.setMagnifierRatio(ratio, x: x, y: y) }
    func readExposure() -> [UInt32: UInt64] {
        Dictionary(uniqueKeysWithValues: bridge.readExposure().map { ($0.key.uint32Value, $0.value.uint64Value) })
    }
    func readBattery() -> [UInt32: UInt64] {
        Dictionary(uniqueKeysWithValues: bridge.readBattery().map { ($0.key.uint32Value, $0.value.uint64Value) })
    }
    func readAllProperties() -> [UInt32: UInt64] {
        Dictionary(uniqueKeysWithValues: bridge.readAllProperties().map { ($0.key.uint32Value, $0.value.uint64Value) })
    }
    func setRawProperty(_ code: UInt32, value: UInt64) throws { try bridge.setRawProperty(code, value: value) }
    func readWhiteBalance() -> WhiteBalance? {
        bridge.readWhiteBalance().map {
            WhiteBalance(mode: $0.mode, modes: $0.modes.map(\.uint16Value), modeSettable: $0.modeSettable,
                         kelvin: Int($0.kelvin), kelvinSettable: $0.kelvinSettable,
                         kelvinMin: Int($0.kelvinMin), kelvinMax: Int($0.kelvinMax), kelvinStep: Int($0.kelvinStep))
        }
    }
    func setWhiteBalanceMode(_ mode: UInt16) throws { try bridge.setWhiteBalanceMode(mode) }
    func setColorTemperature(_ kelvin: UInt16) throws { try bridge.setColorTemperature(kelvin) }
    func releaseSDK() { bridge.releaseSDK() }

    func cameraBridge(_ bridge: CameraBridge, didReceiveFrame jpeg: Data, arrivalNanos: UInt64) {
        delegate?.cameraBackend(self, didReceiveFrame: jpeg, arrivalNanos: arrivalNanos)
    }
    func cameraBridge(_ bridge: CameraBridge, didChange state: CameraBridgeState, message: String) {
        delegate?.cameraBackend(self, didChange: state, message: message)
    }
    func cameraBridgeDidCapture(_ bridge: CameraBridge) { delegate?.cameraBackendDidCapture(self) }
    func cameraBridge(_ bridge: CameraBridge, didDownloadFile path: String) {
        delegate?.cameraBackend(self, didDownloadFile: path)
    }
}

// MARK: Choosing

/// Picks the SDK or libgphoto2 at each connect, from the Sony devices on USB, and forwards everything to that one.
final class AutoCameraBackend: CameraBackend, CameraBackendDelegate {
    weak var delegate: CameraBackendDelegate?
    private let sony = SonySDKBackend()
    private let gphoto = GPhotoBackend()
    private let activeBox: Locked<CameraBackend>

    init() {
        activeBox = Locked(sony)
        sony.delegate = self
        gphoto.delegate = self
    }

    private var active: CameraBackend { activeBox.value }

    var modelName: String? { active.modelName }
    var transferNote: String? { active.transferNote }
    var supportsMagnifier: Bool { active.supportsMagnifier }
    var supportsLiveViewDisplayEffect: Bool { active.supportsLiveViewDisplayEffect }
    func currentLiveViewDisplayEffectOn() -> Int { active.currentLiveViewDisplayEffectOn() }
    func setLiveViewDisplayEffectOn(_ on: Bool) throws { try active.setLiveViewDisplayEffectOn(on) }

    func connect() throws {
        let products = Self.sonyUSBProducts()
        let kind = CameraBackendKind.choose(sonyUSBProducts: products)
        Log.note("Sony devices on USB: \(products.isEmpty ? "none" : products.joined(separator: ", ")); using \(kind.rawValue)")
        activeBox.value = kind == .gphoto2 ? gphoto : sony
        try active.connect()
    }

    func disconnect() { active.disconnect() }
    func setSaveFolder(_ path: String) throws { try active.setSaveFolder(path) }
    func setHalfPress(_ pressed: Bool) throws { try active.setHalfPress(pressed) }
    func fullPress() throws { try active.fullPress() }
    func magnifierRatios() -> [UInt32] { active.magnifierRatios() }
    func currentMagnifierRatio() -> Int32 { active.currentMagnifierRatio() }
    func setMagnifierRatio(_ ratio: UInt32, x: Int32, y: Int32) throws { try active.setMagnifierRatio(ratio, x: x, y: y) }
    func readExposure() -> [UInt32: UInt64] { active.readExposure() }
    func readBattery() -> [UInt32: UInt64] { active.readBattery() }
    func readAllProperties() -> [UInt32: UInt64] { active.readAllProperties() }
    func setRawProperty(_ code: UInt32, value: UInt64) throws { try active.setRawProperty(code, value: value) }
    func readWhiteBalance() -> WhiteBalance? { active.readWhiteBalance() }
    func setWhiteBalanceMode(_ mode: UInt16) throws { try active.setWhiteBalanceMode(mode) }
    func setColorTemperature(_ kelvin: UInt16) throws { try active.setColorTemperature(kelvin) }
    func releaseSDK() { sony.releaseSDK() }

    // Events only count from the backend in use.
    func cameraBackend(_ backend: CameraBackend, didReceiveFrame jpeg: Data, arrivalNanos: UInt64) {
        guard backend === active else { return }
        delegate?.cameraBackend(self, didReceiveFrame: jpeg, arrivalNanos: arrivalNanos)
    }
    func cameraBackend(_ backend: CameraBackend, didChange state: CameraBridgeState, message: String) {
        guard backend === active else { return }
        delegate?.cameraBackend(self, didChange: state, message: message)
    }
    func cameraBackendDidCapture(_ backend: CameraBackend) {
        guard backend === active else { return }
        delegate?.cameraBackendDidCapture(self)
    }
    func cameraBackend(_ backend: CameraBackend, didDownloadFile path: String) {
        guard backend === active else { return }
        delegate?.cameraBackend(self, didDownloadFile: path)
    }

    /// The product names of the Sony devices (vendor 0x054C) on USB.
    static func sonyUSBProducts() -> [String] {
        // Matching on idVendor in the dictionary finds nothing for IOUSBHostDevice, so filter here.
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        func property(_ service: io_object_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        var names: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            if (property(service, "idVendor") as? Int) == 0x054C, let name = property(service, "USB Product Name") as? String {
                names.append(name)
            }
            IOObjectRelease(service)
        }
        return names
    }
}
