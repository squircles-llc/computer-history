import AppKit
import Testing
@testable import App

@MainActor @Suite(.temporaryFolder) struct TimelineWindowControllerTests {
    private func makeController(withFrame: Bool = false, orderIn: @escaping (NSWindow) -> Void) async throws -> TimelineWindowController {
        let directory = TemporaryFolder.current.appending(path: "TimelineWindowControllerTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "TimelineWindowControllerTests-\(UUID().uuidString)")))
        let clock = TestClock()
        if withFrame {
            let indexer = TextIndexer(library: library, clock: clock, reader: TestReader())
            let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
                try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
            }
            pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Document"]), displayID: 1, date: Date() - 5, scale: 1))
            await pipeline.seal()
            await indexer.drain()
        }
        let services = await AppServices(
            preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test(clock: clock)
        )
        let foreground = Foreground(system: Foreground.System(
            requestActivation: {}, makeFrontmost: { true }, frontmostApplication: { nil }, isActive: { true }, keyWindow: { nil },
            activationPolicy: { .accessory }, setActivationPolicy: { _ in }, pointerScreen: { nil }, orderIn: orderIn, orderInWithoutFocus: { _ in },
            runModal: { _ in .abort }, abortModal: { _ in }, beginSavePanel: { _, _ in }, activate: { _ in }
        ), notificationCenter: NotificationCenter())
        return TimelineWindowController(services: services, foreground: foreground)
    }

    @Test(.timeLimit(.minutes(1))) func aSecondPressWhileOpeningKeepsTheOverlayClosed() async throws {
        var shown = 0
        let controller = try await makeController { _ in shown += 1 }

        controller.toggle()
        controller.toggle()
        await controller.opening?.value
        #expect(shown == 0)
        #expect(!controller.isVisible)

        // Pressed three times, the last press asks for it open.
        controller.toggle()
        controller.toggle()
        controller.toggle()
        await controller.opening?.value
        #expect(shown == 1)
    }

    /// The first two movements arrive before the panel exists. The second is
    /// slower and has more drift across the other axis. Lifting Control in
    /// between must neither reverse the swipe nor zoom the timeline.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func theOpeningSwipeKeepsItsDirectionAcrossKeyRelease(vertical: Bool) async throws {
        var panel: NSWindow?
        let controller = try await makeController(withFrame: true) { panel = $0 }
        func send(_ primary: Int32, _ drift: Int32, _ phase: Int64, _ flags: CGEventFlags) throws {
            let scroll = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                wheel1: vertical ? primary : drift, wheel2: vertical ? drift : primary, wheel3: 0
            ))
            scroll.flags = flags
            scroll.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            let event = try #require(NSEvent(cgEvent: scroll))
            #expect(controller.takeScroll(event))
        }
        try send(12, -1, 1, [.maskControl, .maskAlternate])
        try send(2, -5, 2, .maskAlternate)
        try send(0, 0, 4, [])
        await controller.opening?.value
        let window = try #require(panel)
        panel = nil
        let overlay = try #require(window.contentViewController as? TimelineViewController)
        defer {
            overlay.willClose(animated: false)
            window.contentViewController = nil
        }
        let strip = try #require(overlay.view.descendants(ofType: TimelineStripView.self).first)
        let travel = (strip.layout.duration - strip.playheadOffset) * strip.pointsPerSecond
        #expect(abs(travel - 14) < 1, "Travel \(travel), duration \(strip.layout.duration), bounds \(strip.bounds), extent \(strip.scrollView.documentView?.frame ?? .zero), offset \(strip.playheadOffset)")
        #expect(strip.pointsPerSecond == 8)
    }

    private func openPanel() async throws -> (NSWindow, TimelineViewController, TimelineWindowController) {
        var panel: NSWindow?
        let controller = try await makeController(withFrame: true) { panel = $0 }
        controller.show()
        await controller.opening?.value
        let window = try #require(panel)
        panel = nil
        window.maxSize = NSSize(width: 1440, height: 900)
        window.setContentSize(window.maxSize)
        let overlay = try #require(window.contentViewController as? TimelineViewController)
        return (window, overlay, controller)
    }

    /// A swipe that reaches Now or the first recording can turn back before
    /// the fingers lift. The first movement back must leave the end.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aSwipeCanTurnBackWithoutLifting(atNow: Bool) async throws {
        let (window, overlay, controller) = try await openPanel()
        defer {
            withExtendedLifetime(controller) { overlay.willClose(animated: false) }
            window.contentViewController = nil
        }
        let strip = try #require(overlay.view.descendants(ofType: TimelineStripView.self).first)
        let now = try #require(overlay.view.descendants(ofType: NSButton.self).first { $0.accessibilityLabel() == "Return to Now" })
        let direction: Int32 = atNow ? 1 : -1
        func swipe(_ delta: Int32, _ phase: CGScrollPhase) throws {
            let scroll = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: direction * delta, wheel3: 0
            ))
            scroll.flags = []
            scroll.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            window.sendEvent(try #require(NSEvent(cgEvent: scroll)))
        }
        var distance: CGFloat {
            (atNow ? strip.layout.duration - strip.playheadOffset : strip.playheadOffset) * strip.pointsPerSecond
        }
        strip.scroll(byPoints: -24)
        try #require(!now.isHidden)
        try swipe(0, .began)
        try swipe(-Int32(distance.rounded(.up)) - 8, .changed)
        let limit = ContinuousClock.now + .seconds(5)
        while distance > 1, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(abs(distance) < 1)
        #expect(now.isHidden == atNow)

        // Keep moving outwards over several refreshes. Even if AppKit combines
        // all three changes with the first one back, at least 12 points remain.
        for _ in 0..<3 {
            try swipe(-4, .changed)
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(abs(distance) < 1)
        try swipe(0, .changed)
        try swipe(24, .changed)
        let next = ContinuousClock.now + .seconds(5)
        while distance < 1, ContinuousClock.now < next { try await Task.sleep(for: .milliseconds(10)) }
        #expect(distance >= 11 && distance <= 25)
        #expect(!now.isHidden)
        #expect(strip.announcesRest)
        try swipe(0, .ended)
    }

    @Test(.timeLimit(.minutes(1))) func theaterModeTogglesOncePerPressWithSearchFocused() async throws {
        let (window, overlay, _) = try await openPanel()
        defer {
            overlay.willClose(animated: false)
            window.contentViewController = nil
        }
        let editor = try #require(window.firstResponder as? NSTextView)
        let item = try #require(overlay.moreMenu().item(withTitle: "Theater Mode"))
        #expect(item.keyEquivalent == "t")
        #expect(item.keyEquivalentModifierMask == [.control, .option])
        #expect(item.state == .off)

        func toggle(repeatKey: Bool) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.control, .option], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\u{14}", charactersIgnoringModifiers: "t", isARepeat: repeatKey, keyCode: 17
            ))
        }
        window.sendEvent(try toggle(repeatKey: false))
        #expect(overlay.moreMenu().item(withTitle: "Theater Mode")?.state == .on)
        window.sendEvent(try toggle(repeatKey: true))
        #expect(overlay.moreMenu().item(withTitle: "Theater Mode")?.state == .on)
        #expect(window.firstResponder === editor)
        #expect(editor.string.isEmpty)

        try #require(window.makeFirstResponder(overlay))
        try #require(window.performKeyEquivalent(with: toggle(repeatKey: false)))
        #expect(overlay.moreMenu().item(withTitle: "Theater Mode")?.state == .off)
    }

    @Test(.timeLimit(.minutes(1))) func escapeClosesTheOverlayFromSearchAndTheTimeline() async throws {
        let (window, overlay, _) = try await openPanel()
        defer {
            overlay.willClose(animated: false)
            window.contentViewController = nil
        }
        let search = try #require(overlay.view.descendants(ofType: SearchPanelView.self).first)
        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ))
        }
        let escape = try key(53, "\u{1B}")
        // Keep the window in place to send the same key to each responder in turn.
        var closes = 0
        overlay.onClose = { closes += 1 }

        // A marker at Now appears in the same search, without reopening the overlay.
        let marked = try #require(search.descendants(ofType: NSButton.self).first { $0.title == "Marked" })
        let grid = try #require(search.descendants(ofType: SearchResultsGrid.self).first)
        let find = try key(3, "f", .command)
        try #require(window.performKeyEquivalent(with: find))
        overlay.toggleMarker()
        marked.performClick(nil)
        while grid.numberOfItems(inSection: 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        await search.settled()
        try #require(window.performKeyEquivalent(with: find))
        try #require(window.firstResponder is NSTextView)
        window.sendEvent(escape)
        #expect(closes == 1)
        #expect(search.query.isLimitedToMarked)

        let down = try #require(UnicodeScalar(NSDownArrowFunctionKey))
        window.sendEvent(try key(125, String(down)))
        try #require(window.firstResponder === grid)
        #expect(grid.selectionIndexPaths == [IndexPath(item: 0, section: 0)])
        window.sendEvent(escape)
        #expect(closes == 2)
        #expect(search.query.isLimitedToMarked)

        search.onCollapse?()
        #expect(window.firstResponder === overlay)
        window.sendEvent(escape)
        #expect(closes == 3)
        #expect(search.query.isEmpty)
    }
}
