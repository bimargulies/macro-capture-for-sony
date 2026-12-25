// Objective-C interface to the Sony Camera Remote SDK. No C++ in this header,
// so Swift can import it directly. Implementation is in CameraBridge.mm.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class CameraBridge;

/// Receives each line the shim logs (it also goes to stderr), on whatever thread logged it.
typedef void (*CameraBridgeLogFunction)(const char *_Nonnull line);
/// Sets (or, with NULL, clears) the function that receives the shim's log lines.
FOUNDATION_EXTERN void CameraBridgeSetLogFunction(CameraBridgeLogFunction _Nullable function);

typedef NS_ENUM(NSInteger, CameraBridgeState) {
    CameraBridgeStateConnected,
    /// The SDK lost the camera (e.g. powered off) and is trying to reconnect by itself. Only with the SDK's
    /// reconnect on (CAM_SDK_RECONNECT=1); the app also uses it for "connecting".
    CameraBridgeStateReconnecting,
    /// The SDK gave up or reported an error; the owner should tear down and reconnect.
    CameraBridgeStateDisconnected,
};

@protocol CameraBridgeDelegate <NSObject>
/// Called on the SDK polling thread for each NEW live-view frame (duplicates dropped).
/// `arrivalNanos` is CLOCK_UPTIME_RAW in nanoseconds, taken when the frame was fetched.
- (void)cameraBridge:(CameraBridge *)bridge didReceiveFrame:(NSData *)jpeg arrivalNanos:(uint64_t)arrivalNanos;
/// Called on an arbitrary (SDK) thread when the connection state changes.
- (void)cameraBridge:(CameraBridge *)bridge didChangeState:(CameraBridgeState)state message:(NSString *)message;
/// The camera reports the shutter fired and holds the image (it is not on the Mac yet).
- (void)cameraBridgeDidCapture:(CameraBridge *)bridge;
/// The SDK finished transferring a photo into the save folder; `path` is the complete file.
- (void)cameraBridge:(CameraBridge *)bridge didDownloadFile:(NSString *)path;
@end

/// The camera's white balance as raw SDK values. The kelvin range is all 0 if the camera does not give one.
@interface CameraBridgeWhiteBalance : NSObject
@property(nonatomic) uint16_t mode;
/// The modes the camera offers, in its order.
@property(nonatomic, copy) NSArray<NSNumber *> *modes;
@property(nonatomic) BOOL modeSettable;
@property(nonatomic) uint16_t kelvin;
@property(nonatomic) BOOL kelvinSettable;
@property(nonatomic) uint16_t kelvinMin;
@property(nonatomic) uint16_t kelvinMax;
@property(nonatomic) uint16_t kelvinStep;
@end

@interface CameraBridge : NSObject

@property(nonatomic, weak, nullable) id<CameraBridgeDelegate> delegate;
@property(nonatomic, readonly, nullable) NSString *modelName;
@property(nonatomic, readonly) BOOL isConnected;

/// Blocking: initializes the SDK, finds the first camera, connects, and starts the
/// live-view polling thread. Call from a background queue.
- (BOOL)connectWithError:(NSError *_Nullable *_Nullable)error;

/// Stops polling, disconnects, and releases the SDK. Safe to call more than once.
/// MUST be called before the process exits, or the camera keeps a stale session.
- (void)disconnect;

/// Where the SDK writes photos it transfers from the camera. Call after connecting.
- (BOOL)setSaveFolder:(NSString *)path error:(NSError *_Nullable *_Nullable)error;

/// Holds (YES) or releases (NO) the half-press (S1). The camera needs S1 held before a full press will fire.
- (BOOL)setHalfPress:(BOOL)pressed error:(NSError *_Nullable *_Nullable)error;

/// Full press (S2 down, then up). The photo is transferred to the save folder afterwards.
- (BOOL)fullPressWithError:(NSError *_Nullable *_Nullable)error;

/// The magnifier ratio codes the camera accepts, ascending, tenths of a power (47 = x4.7).
/// Excludes "off" and x1.0 (which looks the same as off). Empty if unsupported.
- (NSArray<NSNumber *> *)magnifierRatios;

/// Current exposure settings as raw SDK values, keyed by SDK property code (CrDeviceProperty_*): f-number,
/// shutter speed, ISO, exposure compensation, exposure program, metered-manual level. Properties the camera
/// does not report are absent. Empty if not connected.
- (NSDictionary<NSNumber *, NSNumber *> *)readExposure;

/// The battery properties as raw SDK values, keyed by `CameraBridgePropBatteryRemain` and
/// `CameraBridgePropBatteryLevel`. Properties the camera does not report are absent. Empty if not connected.
- (NSDictionary<NSNumber *, NSNumber *> *)readBattery;

/// Every property the camera reports, for diagnosing the shutter: the current value keyed by SDK property code,
/// and the property's enable flag keyed by code + `CameraBridgeEnableFlagKey`. String properties are left out.
/// Empty if not connected.
- (NSDictionary<NSNumber *, NSNumber *> *)readAllProperties;

/// Sets any property by SDK code, for experiments (e.g. the shutter test). The camera may refuse it later
/// without an error here; read the property back to check.
- (BOOL)setRawProperty:(uint32_t)code value:(uint64_t)value error:(NSError *_Nullable *_Nullable)error;

/// The white balance, or nil if not connected or the camera does not report it.
- (nullable CameraBridgeWhiteBalance *)readWhiteBalance;

/// Sets the white balance mode. The camera takes a moment to report the new one.
- (BOOL)setWhiteBalanceMode:(uint16_t)mode error:(NSError *_Nullable *_Nullable)error;

/// Sets the color temperature. The camera accepts it only in Color Temp mode.
- (BOOL)setColorTemperature:(uint16_t)kelvin error:(NSError *_Nullable *_Nullable)error;

/// The Live View Display Effect (1 = ON, 0 = OFF), or -1 if it could not be read.
- (int)liveViewDisplayEffectOn;

/// Sets the Live View Display Effect: YES = Setting Effect ON (the live view reflects the shooting
/// settings), NO = Setting Effect OFF (a bright preview, for low-light focusing).
- (BOOL)setLiveViewDisplayEffectOn:(BOOL)on error:(NSError *_Nullable *_Nullable)error;

/// The magnifier ratio the camera is using right now (0 = off), or -1 if it could not be read.
- (int)currentMagnifierRatio;

/// Sets the focus magnifier. `ratio` 0 turns it off. `x`,`y` are the centre in the camera's
/// 640x480 coordinate space (0,0 top-left). Takes effect in the live view within a moment.
- (BOOL)setMagnifierRatio:(uint32_t)ratio x:(int)x y:(int)y error:(NSError *_Nullable *_Nullable)error;

/// Set after connecting if the shim had to change the camera's setting so photos reach the Mac
/// (e.g. it was saving to the memory card only). Nil if nothing was changed.
@property(nonatomic, readonly, nullable) NSString *transferNote;

/// Releases the SDK itself. Call once, at process exit, after `disconnect`. The SDK cannot
/// be initialized again in the same process after this.
- (void)releaseSDK;

@end

/// SDK property codes for `readExposure`, mirrored here so Swift need not import the C++ headers.
extern const unsigned CameraBridgeEnableFlagKey;
extern const unsigned CameraBridgePropFNumber;
extern const unsigned CameraBridgePropShutterSpeed;
extern const unsigned CameraBridgePropISO;
extern const unsigned CameraBridgePropExposureBias;
extern const unsigned CameraBridgePropExposureProgram;
extern const unsigned CameraBridgePropMeteredManual;
extern const unsigned CameraBridgePropBatteryRemain;
extern const unsigned CameraBridgePropBatteryLevel;

NS_ASSUME_NONNULL_END
