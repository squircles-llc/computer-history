import AppKit

/// Taps on the trackpad under the user's finger.
///
/// `NSHapticFeedbackManager` is the public way, but on some trackpads nothing is felt
/// from it although the system logs the request (see `Lessons.md`, "Trackpad taps").
/// So the tap is asked of every trackpad's actuator directly, through the private
/// MultitouchSupport framework. The functions are looked up by name; if any is missing
/// the public way is used instead.
enum TrackpadHaptics {
    /// The lightest of the click patterns (1 to 6, from light to strong). The patterns
    /// the system uses for alignment, 15 and 16, are accepted by some trackpads but not
    /// felt; the click patterns all are.
    private static let alignmentActuation: Int32 = 1

    private typealias CreateDeviceList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias GetDeviceID = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias CreateActuator = @convention(c) (UInt64) -> Unmanaged<AnyObject>?
    private typealias OpenOrClose = @convention(c) (AnyObject) -> Int32
    private typealias Actuate = @convention(c) (AnyObject, Int32, UInt32, Float, Float) -> Int32

    private struct Functions {
        let createDeviceList: CreateDeviceList
        let getDeviceID: GetDeviceID
        let createActuator: CreateActuator
        let open: OpenOrClose
        let close: OpenOrClose
        let actuate: Actuate
    }

    private static let functions: Functions? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY),
              let createDeviceList = dlsym(library, "MTDeviceCreateList"),
              let getDeviceID = dlsym(library, "MTDeviceGetDeviceID"),
              let createActuator = dlsym(library, "MTActuatorCreateFromDeviceID"),
              let open = dlsym(library, "MTActuatorOpen"),
              let close = dlsym(library, "MTActuatorClose"),
              let actuate = dlsym(library, "MTActuatorActuate")
        else { return nil }
        return Functions(
            createDeviceList: unsafeBitCast(createDeviceList, to: CreateDeviceList.self),
            getDeviceID: unsafeBitCast(getDeviceID, to: GetDeviceID.self),
            createActuator: unsafeBitCast(createActuator, to: CreateActuator.self),
            open: unsafeBitCast(open, to: OpenOrClose.self),
            close: unsafeBitCast(close, to: OpenOrClose.self),
            actuate: unsafeBitCast(actuate, to: Actuate.self)
        )
    }()

    /// The tap for something catching on a guide.
    static func performAlignment() {
        guard let functions, let devices = functions.createDeviceList()?.takeRetainedValue() as? [AnyObject], !devices.isEmpty else {
            return NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        // Which trackpad the finger is on is not known here, so each one is asked. A
        // trackpad that is not being touched still ticks, faintly.
        for device in devices {
            var identifier: UInt64 = 0
            _ = functions.getDeviceID(Unmanaged.passUnretained(device).toOpaque(), &identifier)
            guard let actuator = functions.createActuator(identifier)?.takeRetainedValue() else { continue }
            guard functions.open(actuator) == 0 else { continue }
            _ = functions.actuate(actuator, alignmentActuation, 0, 0, 2)
            _ = functions.close(actuator)
        }
    }
}
