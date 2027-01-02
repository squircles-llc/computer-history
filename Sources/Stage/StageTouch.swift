#if DEBUG
import AppKit

/// Fingers on a touch screen, made in the app and given to AppKit where the window server's
/// touches arrive, so that the stage can swipe and pinch a window with no touch screen.
///
/// A touch is not an event of the pointer: it reaches a window's gesture recognizers and
/// nothing else, and no public call makes one (`Lessons.md`, "Touch reaches only gesture
/// recognizers" and "The stage"). Everything here is private to macOS and found by name:
/// the HID event of a digitizer with one child for each finger (IOKit), the attributes
/// that name each finger's path (BackBoardServices), the system event of the type that
/// carries such a HID event (SkyLight), and AppKit's environment for touch gestures, which
/// hit-tests the touch and gathers the recognizers as for a real finger. AppKit reads a
/// finger's place as a part of the surface of the touch device the event names, and a Mac
/// has a device for a touched screen only while one is attached, so the stage makes one
/// with the window as its surface, which AppKit finds by its identifier.
///
/// A finger that lands on a view that takes the pointer's events, outside every scroll
/// view, has AppKit follow it as a drag of the pointer, in a loop that reads the event
/// queue. No event made here is in that queue, so such a gesture never returns.
@MainActor
enum StageTouch {
    /// The frames of a gesture, at the display's usual rate.
    private static let stepCount = 12
    private static let stepInterval = 1.0 / 60

    /// One finger from a point of the window to another, lifted while still moving.
    static func swipe(in window: NSWindow, from start: NSPoint, to end: NSPoint) -> String {
        play(in: window) { progress in [NSPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)] }
    }

    /// One finger down at a point and up a frame later, as a remote desktop app sends a tap.
    static func tap(in window: NSWindow, at point: NSPoint, for seconds: Double = 0) -> String {
        play(in: window, steps: Int(seconds / stepInterval)) { _ in [point] }
    }

    /// Two fingers side by side around a point of the window, from one distance apart to another.
    static func pinch(in window: NSWindow, around center: NSPoint, from start: Double, to end: Double) -> String {
        play(in: window) { progress in
            let half = (start + (end - start) * progress) / 2
            return [NSPoint(x: center.x - half, y: center.y), NSPoint(x: center.x + half, y: center.y)]
        }
    }

    /// Sends a gesture one frame at a time: the fingers come down, move and lift.
    private static func play(in window: NSWindow, steps: Int = stepCount, fingers: @escaping (Double) -> [NSPoint]) -> String {
        guard let functions = Functions(), Device(surface: window.frame.size) != nil else { return "no way to make a touch on this Mac" }
        for step in 0...steps + 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) * stepInterval) {
                let phase: Phase = step == 0 ? .down : step > steps ? .up : .moved
                functions.send(fingers(steps == 0 ? 1 : min(Double(step) / Double(steps), 1)), phase, to: window)
            }
        }
        return "ok"
    }

    private enum Phase { case down, moved, up }

    /// A touched screen of the stage's own, which the gesture's events name.
    private struct Device {
        /// No device of the Mac has it: the bytes of "STAGE".
        static let identifier: UInt64 = 0x53_54_41_47_45
        /// The device made last, which AppKit is given for `identifier`.
        private static var current: NSObject?
        private static let isFound = answerForOwnDevice()

        init?(surface: CGSize) {
            let make = NSSelectorFromString("_touchDeviceWithIOHIDDictionary:")
            guard let type = NSClassFromString("NSTouchDevice") as? NSObject.Type, type.responds(to: make), Self.isFound,
                  let device = type.perform(make, with: [
                      // The type AppKit gives a screen that is touched, the Mac's own or an iPad's.
                      "Device ID": Self.identifier, "Device Type": "sidecar",
                      "NSPropertySurfaceWidth_points": surface.width, "NSPropertySurfaceHeight_points": surface.height
                  ] as NSDictionary)?.takeUnretainedValue() as? NSObject
            else { return nil }
            Self.current = device
        }

        /// Has AppKit's search for a device by its identifier find the stage's own.
        private static func answerForOwnDevice() -> Bool {
            typealias Find = @convention(c) (AnyObject, Selector, UInt64) -> Unmanaged<AnyObject>?
            let selector = NSSelectorFromString("touchDeviceFromDeviceID:")
            guard let type = NSClassFromString("NSTouchDevice"), let method = class_getClassMethod(type, selector) else { return false }
            let find = unsafeBitCast(method_getImplementation(method), to: Find.self)
            let answer: @convention(block) (AnyObject, UInt64) -> Unmanaged<AnyObject>? = { type, identifier in
                if identifier == Self.identifier { return Self.current.map { Unmanaged.passUnretained($0) } }
                return find(type, selector, identifier)
            }
            method_setImplementation(method, imp_implementationWithBlock(answer))
            return true
        }
    }

    private struct Functions {
        private typealias Event = UnsafeMutableRawPointer
        private typealias MakeHand = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32, Double, Double, Double, Double, Double, UInt8, UInt8, UInt32) -> Event?
        private typealias MakeFinger = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, Double, Double, Double, Double, Double, UInt8, UInt8, UInt32) -> Event?
        private typealias Append = @convention(c) (Event, Event, UInt32) -> Void
        private typealias SetInteger = @convention(c) (Event, UInt32, Int) -> Void
        private typealias SetSender = @convention(c) (Event, UInt64) -> Void
        private typealias SetAttributes = @convention(c) (Event, AnyObject) -> Void
        private typealias Attach = @convention(c) (CGEvent, Event) -> Void
        private typealias Send = @convention(c) (AnyObject, Selector, NSEvent, Bool) -> Unmanaged<AnyObject>?

        private let makeHand: MakeHand
        private let makeFinger: MakeFinger
        private let append: Append
        private let setInteger: SetInteger
        private let setSender: SetSender
        private let setAttributes: SetAttributes
        private let attach: Attach
        private let pathAttributes: NSObject.Type
        private let digitizerAttributes: NSObject.Type
        private let environment: NSObject
        private static let send = NSSelectorFromString("sendTouchesEventToGestureRecognizers:suppressDirectTouches:")

        init?() {
            dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW)
            func function<T>(_ name: String) -> T? {
                dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
            }
            guard let makeHand: MakeHand = function("IOHIDEventCreateDigitizerEvent"),
                  let makeFinger: MakeFinger = function("IOHIDEventCreateDigitizerFingerEvent"),
                  let append: Append = function("IOHIDEventAppendEvent"),
                  let setInteger: SetInteger = function("IOHIDEventSetIntegerValue"),
                  let setSender: SetSender = function("IOHIDEventSetSenderID"),
                  let setAttributes: SetAttributes = function("BKSHIDEventSetDigitizerAttributes"),
                  let attach: Attach = function("SLEventSetIOHIDEvent"),
                  let pathAttributes = NSClassFromString("BKSHIDEventDigitizerPathAttributes") as? NSObject.Type,
                  let digitizerAttributes = NSClassFromString("BKSHIDEventDigitizerAttributes") as? NSObject.Type,
                  let environment = (NSEvent.self as AnyObject).perform(NSSelectorFromString("_touchGestureEnvironment"))?.takeUnretainedValue() as? NSObject,
                  environment.responds(to: Self.send)
            else { return nil }
            self.makeHand = makeHand
            self.makeFinger = makeFinger
            self.append = append
            self.setInteger = setInteger
            self.setSender = setSender
            self.setAttributes = setAttributes
            self.attach = attach
            self.pathAttributes = pathAttributes
            self.digitizerAttributes = digitizerAttributes
            self.environment = environment
        }

        /// Gives AppKit one frame of a gesture: every finger at its point of the window.
        func send(_ points: [NSPoint], _ phase: Phase, to window: NSWindow) {
            // A HID digitizer tells where a finger is as a part of its surface, from the top left.
            let size = window.frame.size
            let time = mach_absolute_time()
            let isDown: UInt8 = phase == .up ? 0 : 1
            // The bits of what changed: in range and touching as a finger lands or lifts, else its place.
            let change: UInt32 = phase == .moved ? 4 : 3
            // 3 is a hand, the parent of its fingers; 0xB0019 says the surface is a display.
            guard let first = points.first,
                  let hand = makeHand(nil, time, 3, 0, 0, change, 0, first.x / size.width, 1 - first.y / size.height, 0, 0, 0, isDown, isDown, 0)
            else { return }
            defer { Unmanaged<AnyObject>.fromOpaque(hand).release() }
            setInteger(hand, 0xB0019, 1)
            setSender(hand, Device.identifier)
            var paths: [NSObject] = []
            for (index, point) in points.enumerated() {
                guard let finger = makeFinger(nil, time, UInt32(index + 1), UInt32(index + 2), change, point.x / size.width, 1 - point.y / size.height, 0, 0, 0, isDown, isDown, 0) else { return }
                defer { Unmanaged<AnyObject>.fromOpaque(finger).release() }
                setInteger(finger, 0xB0019, 1)
                setSender(finger, Device.identifier)
                append(hand, finger, 0)
                let path = pathAttributes.init()
                path.setValue(index + 1, forKey: "pathIndex")
                path.setValue(index + 2, forKey: "touchIdentifier")
                paths.append(path)
            }
            let attributes = digitizerAttributes.init()
            attributes.setValue(paths, forKey: "pathAttributes")
            setAttributes(hand, attributes)
            // 18 is the system's type of event for a touch on a screen; field 51 names the window.
            guard let carrier = CGEvent(source: nil), let type = CGEventType(rawValue: 18), let windowNumber = CGEventField(rawValue: 51) else { return }
            carrier.type = type
            carrier.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            carrier.setIntegerValueField(windowNumber, value: Int64(window.windowNumber))
            attach(carrier, hand)
            guard let event = NSEvent(cgEvent: carrier), let method = environment.method(for: Self.send) else { return }
            _ = unsafeBitCast(method, to: Send.self)(environment, Self.send, event, false)
        }
    }
}
#endif
