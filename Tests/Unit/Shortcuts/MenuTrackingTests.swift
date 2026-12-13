import AppKit
import Carbon.HIToolbox
import Testing
@testable import App

/// No monitor is installed. The queue owns only the events made for this test.
@MainActor @Suite struct MenuTrackingTests {
    @MainActor private final class Queue {
        var events: [EventRef] = []
        private var created: [EventRef] = []
        var seen = 0
        var examined = 0
        var sent: [Int] = []
        var canRemove = true
        var active = true
        var afterAction: (() -> Void)?

        isolated deinit {
            for event in created { ReleaseEvent(event) }
        }

        func add(_ kind: Int, key: Int? = nil, classID: Int = kEventClassKeyboard) throws {
            var result: EventRef?
            let creation = CreateEvent(nil, OSType(classID), UInt32(kind), 0, 0, &result)
            try #require(creation == noErr)
            let event = try #require(result)
            created.append(event)
            if let key {
                var code = UInt32(key)
                var flags = UInt32(controlKey | optionKey)
                let codeResult = SetEventParameter(event, EventParamName(kEventParamKeyCode), EventParamType(typeUInt32), MemoryLayout<UInt32>.size, &code)
                try #require(codeResult == noErr)
                let flagsResult = SetEventParameter(event, EventParamName(kEventParamKeyModifiers), EventParamType(typeUInt32), MemoryLayout<UInt32>.size, &flags)
                try #require(flagsResult == noErr)
            }
            events.append(event)
        }

        func check() {
            RunLoopLocalEventMonitor.handlePendingKeys(
                count: events.count,
                head: {
                    self.seen += 1
                    return self.events.first
                },
                remove: { event in
                    guard self.canRemove, self.events.first == event else { return false }
                    self.events.removeFirst()
                    return true
                },
                action: { event in
                    self.examined += 1
                    guard self.active, let key = HotKeyCenter.rawKey(event), key.code == kVK_ANSI_M,
                          key.modifiers == controlKey | optionKey else { return nil }
                    let kind = Int(GetEventKind(event))
                    return {
                        self.sent.append(kind)
                        self.afterAction?()
                    }
                }
            )
        }
    }

    @Test func pointerMotionAndOtherInputStayAtTheHead() throws {
        for (type, kind) in [
            (kEventClassMouse, kEventMouseMoved), (kEventClassMouse, kEventMouseDown),
            (kEventClassTablet, kEventTabletPoint), (kEventClassApplication, kEventAppActivated)
        ] {
            let queue = Queue()
            try queue.add(kind, classID: type)
            try queue.add(kEventRawKeyDown, key: kVK_ANSI_M)
            let original = queue.events
            for _ in 0..<20 { queue.check() }
            #expect(queue.seen == 20 && queue.examined == 0)
            #expect(queue.events == original && queue.sent.isEmpty)
        }
    }

    @Test func theMenuRetainsNavigationCommandsAndRepeatsInOrder() throws {
        for key in [kVK_Escape, kVK_DownArrow, kVK_ANSI_T, kVK_ANSI_C, kVK_ANSI_I, nil] {
            let queue = Queue()
            try queue.add(kEventRawKeyDown, key: key)
            try queue.add(kEventRawKeyUp, key: kVK_ANSI_M)
            let original = queue.events
            queue.check()
            #expect(queue.events == original && queue.sent.isEmpty)
        }
        let queue = Queue()
        try queue.add(kEventRawKeyRepeat, key: kVK_ANSI_M)
        queue.check()
        #expect(queue.events.count == 1 && queue.examined == 0 && queue.sent.isEmpty)
    }

    @Test func aMarkerPressIsRemovedBeforeItsActionAndDeliveredOnce() throws {
        let queue = Queue()
        try queue.add(kEventRawKeyDown, key: kVK_ANSI_M)
        try queue.add(kEventRawKeyUp, key: kVK_ANSI_M)
        try queue.add(kEventRawKeyDown, key: kVK_Escape)
        let last = queue.events.last
        queue.afterAction = { [unowned queue] in
            #expect(queue.events.count + queue.sent.count == 3)
        }
        queue.check()
        queue.check()
        #expect(queue.sent == [kEventRawKeyDown, kEventRawKeyUp])
        #expect(queue.events.count == 1 && queue.events.first == last)
    }

    @Test func aFailedRemovalCannotFireAndTheInitialCountBoundsWork() throws {
        let queue = Queue()
        try queue.add(kEventRawKeyDown, key: kVK_ANSI_M)
        queue.canRemove = false
        queue.check()
        #expect(queue.events.count == 1 && queue.sent.isEmpty)
        let first = try #require(queue.events.first)
        queue.canRemove = true
        queue.afterAction = { [unowned queue] in queue.events.append(first) }
        queue.check()
        #expect(queue.sent == [kEventRawKeyDown] && queue.events == [first])
    }

    @Test func endingTrackingStopsTheCurrentBatch() throws {
        let queue = Queue()
        try queue.add(kEventRawKeyDown, key: kVK_ANSI_M)
        try queue.add(kEventRawKeyUp, key: kVK_ANSI_M)
        let last = queue.events.last
        queue.afterAction = { [unowned queue] in queue.active = false }
        queue.check()
        #expect(queue.sent == [kEventRawKeyDown])
        #expect(queue.events.count == 1 && queue.events.first == last)
    }

    @Test func appKitConsumesOnlyHandledFunctionKeys() throws {
        var received: [Int] = []
        func action(_ code: Int, _ flags: Int, _ kind: Int) -> (() -> Void)? {
            guard code == kVK_F2 else { return nil }
            return { received.append(kind) }
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            for key in [kVK_F2, kVK_Escape] {
                let event = try #require(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: .function, timestamp: 0, windowNumber: 0,
                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(key)
                ))
                let result = HotKeyCenter.handleMenuKey(event, action: action)
                if key == kVK_F2 { #expect(result == nil) } else { #expect(result === event) }
            }
        }
        #expect(received == [kEventRawKeyDown, kEventRawKeyUp])
    }
}
