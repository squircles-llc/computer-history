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

    @Test(.timeLimit(.minutes(1))) func escapeClosesTheOverlayFromSearchAndTheTimeline() async throws {
        var panel: NSWindow?
        let controller = try await makeController(withFrame: true) { panel = $0 }
        controller.show()
        await controller.opening?.value
        let window = try #require(panel)
        panel = nil
        window.maxSize = NSSize(width: 1440, height: 900)
        window.setContentSize(window.maxSize)
        let overlay = try #require(window.contentViewController as? TimelineViewController)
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
