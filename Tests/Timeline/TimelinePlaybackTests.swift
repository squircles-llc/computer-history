import AppKit
import Synchronization
import Testing
@testable import App

/// The overlay's Play button: what it asks of the player, the timeline that follows the
/// sound, and the silence while the user moves the timeline. The output is a clock that hears what it is given at the speed of sound and
/// plays nothing.
///
/// The tests run one after another: each makes an overlay on the main actor, and a test's
/// time limit counts from its start.
@MainActor @Suite(.temporaryFolder, .serialized) struct TimelinePlaybackTests {
    /// An output that hears 16,000 samples a second from its start on and makes no sound.
    private final class ClockOutput: SoundOutput {
        private struct State {
            var start: ContinuousClock.Instant?
            var givenSampleCount = 0
            var startCount = 0
            var flushCount = 0
        }

        private let state = Mutex(State())

        func start() throws {
            state.withLock {
                $0.start = .now
                $0.givenSampleCount = 0
                $0.startCount += 1
            }
        }

        func stop() { state.withLock { $0.start = nil } }

        func flush() {
            state.withLock {
                guard $0.start != nil else { return }
                $0.start = .now
                $0.givenSampleCount = 0
                $0.flushCount += 1
            }
        }

        func enqueue(_ samples: [Float]) { state.withLock { $0.givenSampleCount += samples.count } }

        var waitingSampleCount: Int {
            state.withLock { state in
                guard let start = state.start else { return .max }
                let heard = Int((ContinuousClock.now - start) / .seconds(1) * Double(SoundTrack.sampleRate))
                state.givenSampleCount = max(state.givenSampleCount, heard)
                return state.givenSampleCount - heard
            }
        }

        var isStarted: Bool { state.withLock { $0.start != nil } }
        var startCount: Int { state.withLock { $0.startCount } }
        var flushCount: Int { state.withLock { $0.flushCount } }
    }

    @MainActor private struct Overlay {
        let controller: TimelineViewController
        let window: NSWindow
        let output: ClockOutput

        private func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        var strip: TimelineStripView { descendants(of: controller.view).compactMap { $0 as? TimelineStripView }[0] }
        /// The button that plays or pauses, whatever it says now.
        var playButton: NSButton? {
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first { ["Play", "Pause"].contains($0.accessibilityLabel() ?? "") }
        }

        func close() {
            controller.willClose(animated: true)
            window.contentView = NSView()
            window.close()
        }
    }

    /// The overlay over ten minutes of one window, moved to 400 seconds ago.
    private func makeOverlay() async throws -> Overlay {
        let directory = TemporaryFolder.current.appending(path: "TimelinePlaybackTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "TimelinePlaybackTests-\(UUID().uuidString)")))
        let output = ClockOutput()
        var system = SystemSources.test()
        system.sound.makeSoundOutput = { output }
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
        }
        let now = Date()
        for secondsAgo in [600.0, 400, 200, 5] {
            pipeline.submit(CaptureSample(
                pixelBuffer: TestImages.pixelBuffer(lines: ["\(Int(secondsAgo)) seconds ago"]), displayID: 1,
                date: now.addingTimeInterval(-secondsAgo)
            ))
        }
        await pipeline.seal()
        await indexer.drain()

        let controller = TimelineViewController(services: services)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1920, height: 1080), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1920, height: 1080))
        controller.view.layoutSubtreeIfNeeded()
        await controller.prepare(on: nil, opening: .present)
        controller.scrub(byPoints: 400 * 8)
        return Overlay(controller: controller, window: window, output: output)
    }

    /// Waits until `condition` holds, for at most ten seconds.
    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test(.timeLimit(.minutes(1))) func playMovesTheTimelineAtTheSpeedOfTheClockUntilPause() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        let button = try #require(overlay.playButton)
        #expect(button.accessibilityLabel() == "Play" && button.toolTip == "Play")
        #expect(!overlay.output.isStarted)

        let origin = overlay.strip.playheadOffset
        button.performClick(nil)
        #expect(button.accessibilityLabel() == "Pause" && button.toolTip == "Pause")
        try await wait { overlay.output.isStarted }
        #expect(overlay.output.isStarted)
        let started = ContinuousClock.now
        try await wait { overlay.strip.playheadOffset - origin >= 1 }
        let passed = (ContinuousClock.now - started) / .seconds(1)
        // A second of the recording in about a second, at eight points a second.
        #expect(overlay.strip.playheadOffset - origin >= 1)
        #expect(passed > 0.7 && passed < 2)

        // Space is the same switch.
        let space = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        #expect(overlay.controller.performKey(with: space))
        #expect(button.accessibilityLabel() == "Play")
        try await wait { !overlay.output.isStarted }
        #expect(!overlay.output.isStarted)
        let paused = overlay.strip.playheadOffset
        try await Task.sleep(for: .milliseconds(200))
        #expect(overlay.strip.playheadOffset == paused)
    }

    @Test(.timeLimit(.minutes(1))) func theOverlayStopsPlayingWhenItClosesAndOpensSilent() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        let button = try #require(overlay.playButton)
        button.performClick(nil)
        try await wait { overlay.output.isStarted }
        #expect(overlay.output.isStarted)

        overlay.controller.willClose(animated: true)
        #expect(button.accessibilityLabel() == "Play")
        try await wait { !overlay.output.isStarted }
        #expect(!overlay.output.isStarted)

        await overlay.controller.prepare(on: nil, opening: .resumed)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!overlay.output.isStarted)
        #expect(overlay.output.startCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aJumpWhilePlayingPlaysOnFromThere() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try #require(overlay.playButton).performClick(nil)
        try await wait { overlay.output.isStarted }
        // Two hundred seconds back, at once.
        let origin = overlay.strip.playheadOffset
        overlay.controller.scrub(byPoints: 200 * 8)
        let landed = overlay.strip.playheadOffset
        #expect(abs((origin - landed) - 200) < 1)
        // The sound goes on from the new place: the timeline moves on from it, not back.
        try await wait { overlay.strip.playheadOffset - landed >= 0.5 }
        let offset = overlay.strip.playheadOffset
        #expect(offset - landed >= 0.5 && offset - landed < 3)
    }

    /// Moves the timeline as a scroll does: the scroll view's own position changes.
    private func scroll(_ strip: TimelineStripView, bySeconds seconds: TimeInterval) {
        let clip = strip.scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX + seconds * 8, y: 0))
        strip.scrollView.reflectScrolledClipView(clip)
    }

    @Test(.timeLimit(.minutes(1))) func nothingPlaysDuringAScrollAndTheSoundGoesOnWhereTheScrollViewSaysItEnded() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try #require(overlay.playButton).performClick(nil)
        try await wait { overlay.output.isStarted }
        let origin = overlay.strip.playheadOffset
        try await wait { overlay.strip.playheadOffset - origin >= 0.3 }

        // A gesture: the scroll view says when it begins and, after its momentum, when it has ended.
        let scrollView = overlay.strip.scrollView
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        for _ in 0..<10 {
            scroll(overlay.strip, bySeconds: -10)
            try await Task.sleep(for: .milliseconds(20))
        }
        let landed = overlay.strip.playheadOffset
        #expect(abs((origin - landed) - 100) < 3)
        // What waited in the output was let go of, once, and the output stays open.
        try await wait { overlay.output.flushCount >= 1 }
        #expect(overlay.output.flushCount == 1)
        #expect(overlay.output.isStarted)
        // While the gesture goes on, however long, the sound does not move the timeline.
        try await Task.sleep(for: .milliseconds(400))
        #expect(overlay.strip.playheadOffset == landed)
        #expect(overlay.output.flushCount == 1)

        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        try await wait { overlay.strip.playheadOffset - landed >= 0.5 }
        let offset = overlay.strip.playheadOffset
        #expect(offset - landed >= 0.5 && offset - landed < 3)
        #expect(overlay.output.startCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aMovementWhoseEndNothingAnnouncesIsOverWhenNoneFollows() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try #require(overlay.playButton).performClick(nil)
        try await wait { overlay.output.isStarted }
        let origin = overlay.strip.playheadOffset
        // A wheel that turns in steps: positions change, and no gesture is announced.
        for _ in 0..<5 {
            scroll(overlay.strip, bySeconds: -10)
            try await Task.sleep(for: .milliseconds(30))
        }
        let landed = overlay.strip.playheadOffset
        #expect(abs((origin - landed) - 50) < 3)
        try await wait { overlay.strip.playheadOffset - landed >= 0.5 }
        let offset = overlay.strip.playheadOffset
        #expect(offset - landed >= 0.5 && offset - landed < 3)
        #expect(overlay.output.startCount == 1)
    }
}
