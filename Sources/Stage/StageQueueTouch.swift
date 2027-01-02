#if DEBUG
import AppKit
import Carbon.HIToolbox
import QuartzCore

/// Test-only, macOS 27.3 arm64. Points are in the window's unflipped base coordinates.
/// "ok" means the first frame was queued. Keep running AppKit to deliver subsequent frames.
@MainActor
enum StageQueueTouch {
    static func tap(in window: NSWindow, at point: NSPoint, for seconds: Double = 0) -> String {
        begin(in: window, points: [point], duration: seconds)
    }

    static func hold(in window: NSWindow, at point: NSPoint) -> String {
        begin(in: window, points: [point], duration: nil)
    }

    /// A finger that goes down and whose lift is never sent, as when a touch's last event is
    /// lost. The device stays, so later touches come from the same one.
    static func lost(in window: NSWindow, at point: NSPoint) -> String {
        let result = begin(in: window, points: [point], duration: nil)
        guard result == "ok", let hand = hands[window.windowNumber], let gesture = hand.hold(at: point) else { return result }
        hand.forget(gesture)
        return "ok"
    }

    /// Lift the hold that began at this exact window point.
    static func up(in window: NSWindow, at point: NSPoint) -> String {
        guard valid(point) else { return "Invalid lift point" }
        guard let hand = hands[window.windowNumber], hand.window === window,
              let gesture = hand.hold(at: point) else { return "No held finger at this point in this window" }
        do {
            try hand.send(.up, gesture)
            return "ok"
        } catch {
            return String(describing: error)
        }
    }

    static func swipe(in window: NSWindow, from start: NSPoint, to end: NSPoint, seconds: Double) -> String {
        guard seconds > 0, valid(end) else { return "Invalid swipe duration or endpoint" }
        return begin(in: window, points: [start], duration: seconds, end: end)
    }

    static func two(in window: NSWindow, at first: NSPoint, and second: NSPoint) -> String {
        begin(in: window, points: [first, second], duration: 0.04)
    }

    // AppKit tracks prior touches by sender and target window. Each target is one surface.
    private static var hands: [Int: Hand] = [:]
    private static let functions = Result { try Functions() }
    private static let interval = 1.0 / 60

    private static func valid(_ p: NSPoint) -> Bool {
        abs(p.x) <= CGFloat(Int32.max) && abs(p.y) <= CGFloat(Int32.max)
    }

    private static func begin(in window: NSWindow, points: [NSPoint], duration: Double?, end: NSPoint? = nil) -> String {
        if let duration, !duration.isFinite || duration < 0 { return "Invalid touch duration" }
        let bounds = NSRect(origin: .zero, size: window.frame.size)
        guard points.allSatisfy({ valid($0) && bounds.contains($0) }) else { return "Touch starts outside the window" }
        do {
            for hand in hands.values where hand.window?.windowNumber != hand.number { hand.finish() }
            let number = window.windowNumber
            guard number > 0, UInt32(exactly: number) != nil, window.isVisible,
                  NSApp?.window(withWindowNumber: number) === window else {
                throw Failure("Expected a visible window of this application")
            }
            if let previous = hands[number], previous.window !== window { previous.finish() }
            let hand = try hands[number] ?? Hand(window: window, functions: functions.get())
            hands[number] = hand
            try hand.begin(points, duration: duration, end: end)
            return "ok"
        } catch {
            return String(describing: error)
        }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    // Digitizer change mask bits for range (1), touch (2), position (4), and cancellation (0x80).
    private enum Phase: Int { case down = 7, stationary = 0, move = 4, up = 3, cancel = 0x83 }

    private struct Finger {
        let id: Int
        let point: NSPoint
        let phase: Phase
        var touching: Bool { phase != .up && phase != .cancel }
    }

    /// Main-queue dispatch blocks can stall while a recognizer is inside a tracking loop.
    @discardableResult
    private static func later(_ delay: Double, _ work: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { work() }
        }
        for mode: RunLoop.Mode in [.common, .eventTracking, .modalPanel] {
            RunLoop.main.add(timer, forMode: mode)
        }
        return timer
    }

    @MainActor
    private final class Gesture {
        let firstID: Int
        let held: Bool
        var points: [NSPoint]
        weak var nextFrame: Timer?

        init(firstID: Int, points: [NSPoint], held: Bool) {
            self.firstID = firstID
            self.points = points
            self.held = held
        }
    }

    @MainActor
    private final class Hand: NSObject {
        weak var window: NSWindow?
        let number: Int
        private let functions: Functions
        private let sender: UInt64
        private let devices: NSMutableArray
        private let device: AnyObject
        private var gestures: [Gesture] = []
        private var nextID = 1
        private var lastEvent: EventRef?
        /// Set once a finger was lost: the device then stays for the window's later touches.
        private var keepsDevice = false

        init(window: NSWindow, functions: Functions) throws {
            // AppKit searches this process's list by HID sender, then remembers fingers per target.
            let initialize = NSSelectorFromString("_initWithIOHIDDictionary:")
            let list = NSSelectorFromString("touchDevices")
            let find = NSSelectorFromString("_touchDeviceFromTrueDeviceID:")
            guard let type = NSClassFromString("NSTouchDevice") as? NSObject.Type,
                  let deviceClass, let initializer = class_getInstanceMethod(type, initialize),
                  type.responds(to: list),
                  let method = class_getClassMethod(type, find),
                  let devices = type.perform(list)?.takeUnretainedValue() as? NSMutableArray else {
                throw Failure("AppKit touch device registry is unavailable")
            }
            typealias Lookup = @convention(c) (AnyClass, Selector, UInt64) -> Unmanaged<AnyObject>?
            let lookup = unsafeBitCast(method_getImplementation(method), to: Lookup.self)
            // Each hand can outlive its last post, even across a nested popUp.
            let sender = 0x5351_0000_0000_0000 | UInt64.random(in: 1...0x0000_ffff_ffff_ffff)
            let properties: NSDictionary = [
                "Device ID": sender, "Device Type": "sidecar",
                "NSPropertySurfaceWidth_points": window.frame.width,
                "NSPropertySurfaceHeight_points": window.frame.height
            ]
            // The AppKit factory always allocates the base class. Use its initializer
            // on the local subclass instead. An Objective-C init consumes a +1 receiver.
            typealias Initialize = @convention(c) (Unmanaged<AnyObject>, Selector, NSDictionary) -> Unmanaged<AnyObject>?
            let make = unsafeBitCast(method_getImplementation(initializer), to: Initialize.self)
            guard lookup(type, find, sender) == nil,
                  let instance = class_createInstance(deviceClass, 0),
                  let device = make(.passRetained(instance as AnyObject), initialize, properties)?.takeRetainedValue() else {
                throw Failure("Could not create a local touch device")
            }
            devices.add(device)
            guard lookup(type, find, sender)?.takeUnretainedValue() === device else {
                devices.removeObject(identicalTo: device)
                throw Failure("AppKit did not recognize the touch sender")
            }
            self.window = window
            self.number = window.windowNumber
            self.functions = functions
            self.sender = sender
            self.devices = devices
            self.device = device
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(closing),
                                                   name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func closing(_ note: Notification) { finish() }

        func hold(at point: NSPoint) -> Gesture? {
            gestures.first { $0.held && $0.points[0] == point }
        }

        func begin(_ points: [NSPoint], duration: Double?, end: NSPoint?) throws {
            if duration == nil, hold(at: points[0]) != nil { throw Failure("Already holding this point") }
            let gesture = Gesture(firstID: nextID, points: points, held: duration == nil)
            nextID += points.count
            gestures.append(gesture)
            try send(.down, gesture)
            guard let duration else { return }
            let delay = duration == 0 ? interval : duration
            let start = ProcessInfo.processInfo.systemUptime
            @MainActor func tick() {
                guard hands[number] === self else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                do {
                    if let end {
                        let t = min(1, elapsed / delay)
                        let p = points[0]
                        let point = t == 1 ? end : NSPoint(x: p.x + (end.x - p.x) * t, y: p.y + (end.y - p.y) * t)
                        if point != gesture.points[0] { try send(.move, gesture, at: point) }
                        if t < 1 {
                            gesture.nextFrame = later(min(interval, delay - elapsed), tick)
                            return
                        }
                    }
                    try send(.up, gesture)
                } catch {
                    NSLog("StageQueueTouch: %@", String(describing: error))
                }
            }
            gesture.nextFrame = later(end == nil ? delay : min(delay, interval), tick)
        }

        func send(_ phase: Phase, _ gesture: Gesture, at point: NSPoint? = nil) throws {
            do {
                try post(phase, gesture, at: point)
            } catch {
                if phase != .down { try? post(.cancel, gesture) }
                remove(gesture)
                throw error
            }
            if let point { gesture.points[0] = point }
            if phase == .up { remove(gesture) }
        }

        private func post(_ phase: Phase, _ changed: Gesture, at point: NSPoint? = nil) throws {
            guard let window, window.windowNumber == number,
                  NSApp?.window(withWindowNumber: number) === window else { throw Failure("Window went away") }
            // A timer changes only its own fingers. Include the others at their last posted
            // positions, even when the preceding frame has not been dequeued yet.
            let fingers = gestures.flatMap { gesture in
                gesture.points.enumerated().map { i, p in
                    Finger(id: gesture.firstID + i, point: gesture === changed ? point ?? p : p,
                           phase: gesture === changed ? phase : .stationary)
                }
            }
            let event = try functions.event(fingers, frame: window.frame, number: number, sender: sender)
            // Leave NSEvent creation and the stateful NSTouch decode to AppKit at dequeue time.
            var ref: EventRef?
            let status = CreateEventWithCGEvent(nil, event, 0, &ref)
            guard status == noErr, let ref else { throw Failure("CreateEventWithCGEvent failed (\(status))") }
            let posted = PostEventToQueue(GetMainEventQueue(), ref, EventPriority(kEventPriorityStandard))
            guard posted == noErr else {
                ReleaseEvent(ref)
                throw Failure("PostEventToQueue failed (\(posted))")
            }
            if let lastEvent { ReleaseEvent(lastEvent) }
            lastEvent = ref
        }

        private func remove(_ gesture: Gesture) {
            gesture.nextFrame?.invalidate()
            gestures.removeAll { $0 === gesture }
            if gestures.isEmpty, !keepsDevice { finish() }
        }

        /// Stops sending the gesture's fingers, in later events too, without lifting them.
        func forget(_ gesture: Gesture) {
            keepsDevice = true
            gesture.nextFrame?.invalidate()
            gestures.removeAll { $0 === gesture }
        }

        func finish() {
            for gesture in gestures { gesture.nextFrame?.invalidate() }
            gestures.removeAll()
            NotificationCenter.default.removeObserver(self)
            if hands[number] === self { hands[number] = nil }
            retireWhenDequeued()
        }

        // The queue retains the event but cannot keep its sender registered for us.
        // Keep our Create reference until AppKit takes that exact last event.
        private func retireWhenDequeued() {
            if let lastEvent {
                if IsEventInQueue(GetMainEventQueue(), lastEvent) {
                    later(interval) { self.retireWhenDequeued() }
                    return
                }
                ReleaseEvent(lastEvent)
                self.lastEvent = nil
            }
            devices.removeObject(identicalTo: device)
        }
    }

    // AppKit 27.3 maps every repeated, touching digitizer child to .moved, even
    // with a zero change mask. Omitting the child can cancel a long hold. Only
    // our own device normalizes unchanged positions, when AppKit saves the new
    // touches and before it routes the event. No AppKit methods are replaced.
    private static let deviceClass: AnyClass? = {
        let store = NSSelectorFromString("setTouches:forTargetId:")
        guard let base = NSClassFromString("NSTouchDevice"),
              let method = class_getInstanceMethod(base, store),
              let phase = class_getInstanceVariable(NSTouch.self, "_phase"),
              ivar_getTypeEncoding(phase).map({ String(cString: $0) }) == "Q",
              NSTouch.accessInstanceVariablesDirectly,
              let subclass = objc_allocateClassPair(base, "StageQueueTouchDevice", 0) else { return nil }
        typealias Store = @convention(c) (AnyObject, Selector, NSSet?, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Store.self)
        let save: @convention(block) (AnyObject, NSSet?, Int) -> Void = { device, touches, target in
            if let touches {
                for case let touch as NSTouch in touches where touch.phase == .moved && touch.type == .direct {
                    if touch.location(in: nil) == touch.previousLocation(in: nil) {
                        touch.setValue(NSTouch.Phase.stationary.rawValue, forKey: "phase")
                    }
                }
            }
            original(device, store, touches, target)
        }
        let implementation = imp_implementationWithBlock(save)
        guard class_addMethod(subclass, store, implementation, method_getTypeEncoding(method)) else {
            imp_removeBlock(implementation)
            objc_disposeClassPair(subclass)
            return nil
        }
        objc_registerClassPair(subclass)
        return subclass
    }()

    private struct Functions {
        let create: @convention(c) (CFAllocator?, UInt32, UInt64, UInt32) -> Unmanaged<AnyObject>?
        let integer: @convention(c) (AnyObject, UInt32, Int) -> Void
        let coordinate: @convention(c) (AnyObject, UInt32, Double) -> Void
        let append: @convention(c) (AnyObject, AnyObject, UInt32) -> Void
        let setSender: @convention(c) (AnyObject, UInt64) -> Void
        let attach: @convention(c) (CGEvent, AnyObject) -> Void
        let windowLocation: @convention(c) (CGEvent, CGPoint) -> Void
        let transform: @convention(c) (CGEvent, UnsafeRawPointer) -> Void
        let timebase: mach_timebase_info_data_t

        init() throws {
            guard let io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
                  let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
            else { throw Failure("Could not load IOKit or SkyLight") }
            func load<T>(_ library: UnsafeMutableRawPointer, _ name: String) throws -> T {
                guard let symbol = dlsym(library, name) else { throw Failure("Missing \(name)") }
                return unsafeBitCast(symbol, to: T.self)
            }
            create = try load(io, "IOHIDEventCreate")
            integer = try load(io, "IOHIDEventSetIntegerValue")
            coordinate = try load(io, "IOHIDEventSetDoubleValue")
            append = try load(io, "IOHIDEventAppendEvent")
            setSender = try load(io, "IOHIDEventSetSenderID")
            attach = try load(sky, "SLEventSetIOHIDEvent")
            windowLocation = try load(sky, "SLEventSetWindowLocation")
            transform = try load(sky, "SLEventSetLocalToDesktopTransform")
            var info = mach_timebase_info_data_t()
            guard mach_timebase_info(&info) == KERN_SUCCESS else { throw Failure("Missing Mach timebase") }
            timebase = info
        }

        func event(_ fingers: [Finger], frame: NSRect, number: Int, sender: UInt64) throws -> CGEvent {
            guard let cg = CGEvent(source: nil), let type = CGEventType(rawValue: 18) else {
                throw Failure("Cannot create direct touch carrier")
            }
            let ticks = mach_absolute_time()
            let n = UInt64(timebase.numer), d = UInt64(timebase.denom)
            // Flag 0x4 selects window-local points measured from the top left on this path.
            func node(_ index: Int, _ p: NSPoint, mask: Int, active: Bool) throws -> AnyObject {
                let hand = index == 0
                guard let hid = create(nil, 11, ticks, hand ? 7 : 5)?.takeRetainedValue() else {
                    throw Failure("Cannot create digitizer event")
                }
                coordinate(hid, 0xb0000, p.x)
                coordinate(hid, 0xb0001, frame.height - p.y)
                integer(hid, 0xb0004, hand ? 3 : 2) // transducer
                integer(hid, 0xb0005, index)        // path
                integer(hid, 0xb0006, index)        // identity, stable through lift
                integer(hid, 0xb0007, mask)
                integer(hid, 0xb0008, active ? 1 : 0)
                integer(hid, 0xb0009, active ? 1 : 0)
                integer(hid, 0xb0019, 1)            // integrated display
                setSender(hid, sender)
                return hid
            }
            let center = CGPoint(x: fingers.map(\.point.x).reduce(0, +) / CGFloat(fingers.count),
                                 y: fingers.map(\.point.y).reduce(0, +) / CGFloat(fingers.count))
            let hand = try node(0, center, mask: fingers.reduce(0) { $0 | $1.phase.rawValue },
                                active: fingers.contains(where: \.touching))
            for finger in fingers {
                append(hand, try node(finger.id, finger.point, mask: finger.phase.rawValue, active: finger.touching), 0)
            }
            let height = CGDisplayBounds(CGMainDisplayID()).height
            let origin = CGPoint(x: frame.minX, y: height - frame.maxY)
            let local = CGPoint(x: center.x, y: frame.height - center.y)
            cg.type = type
            cg.flags = []
            cg.timestamp = ticks / d * n + (ticks % d) * n / d
            cg.location = CGPoint(x: origin.x + local.x, y: origin.y + local.y)
            windowLocation(cg, local)
            func field(_ key: UInt32, _ value: Int64) throws {
                guard let field = CGEventField(rawValue: key) else { throw Failure("Missing CG field \(key)") }
                cg.setIntegerValueField(field, value: value)
            }
            try field(51, Int64(number)) // AppKit window number
            try field(87, Int64(bitPattern: sender))
            try field(106, Int64(frame.height))
            try field(107, Int64(height))
            try field(169, Int64(bitPattern: ticks))
            var matrix = CATransform3DMakeTranslation(origin.x, origin.y, 0)
            transform(cg, &matrix)
            attach(cg, hand)
            return cg
        }
    }
}
#endif
