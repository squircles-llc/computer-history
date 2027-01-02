import AppKit
import Synchronization
import Testing
@testable import App

/// The overlay's Play button: what it asks of the player, the timeline that follows the
/// sound, and the silence while the user moves the timeline.
///
/// Time is the test's own: the services wait on a `TestClock`, and the output is a stand-in
/// for a device that hears what it is given at the speed of that clock and plays nothing.
/// The overlay's window is not shown, so its display link never fires: a test does what
/// the link does at each refresh, `followPlayback(at:)`, for a time on the same clock. A
/// test moves the clock itself, so every position it checks is exact, however busy the Mac
/// is; what it waits for in real time is only work getting done, under the time limit. So
/// the tests run beside each other and beside other tests, each overlay on its own clock.
@MainActor @Suite(.temporaryFolder) struct TimelinePlaybackTests {
    /// An output that hears 16,000 samples a second of the test's clock from its start on
    /// and makes no sound.
    private final class ClockOutput: SoundOutput {
        private struct State {
            /// When on the clock the output was started or last flushed.
            var start: TimeInterval?
            /// Where on the count of samples since `start` what was given ends.
            var givenSampleCount = 0.0
            var enqueuedSampleCount = 0
            var startCount = 0
            var flushCount = 0

            func waitingSampleCount(at hostTime: TimeInterval) -> Double {
                guard let start else { return .infinity }
                return max(givenSampleCount - (hostTime - start) * Double(SoundTrack.sampleRate), 0)
            }
        }

        private let clock: TestClock
        private let state = Mutex(State())

        init(clock: TestClock) {
            self.clock = clock
        }

        func start() throws {
            let now = clock.hostTime
            state.withLock {
                $0.start = now
                $0.givenSampleCount = 0
                $0.enqueuedSampleCount = 0
                $0.startCount += 1
            }
        }

        func stop() { state.withLock { $0.start = nil } }

        func flush() {
            let now = clock.hostTime
            state.withLock {
                guard $0.start != nil else { return }
                $0.start = now
                $0.givenSampleCount = 0
                $0.enqueuedSampleCount = 0
                $0.flushCount += 1
            }
        }

        func enqueue(_ samples: [Float]) {
            let now = clock.hostTime
            state.withLock { state in
                guard let start = state.start else { return }
                let heard = (now - start) * Double(SoundTrack.sampleRate)
                state.givenSampleCount = max(state.givenSampleCount, heard) + Double(samples.count)
                state.enqueuedSampleCount += samples.count
            }
        }

        var waitingSampleCount: Int {
            let now = clock.hostTime
            return state.withLock { state in
                let waiting = state.waitingSampleCount(at: now)
                return waiting.isFinite ? Int(waiting) : .max
            }
        }

        func takePlayed() -> [PlayedSound] { [] }
        func heardSampleCount(at hostTime: TimeInterval) -> Double {
            state.withLock { state in
                let waiting = state.waitingSampleCount(at: hostTime)
                return waiting.isFinite ? min(max(Double(state.enqueuedSampleCount) - waiting, 0), Double(state.enqueuedSampleCount)) : 0
            }
        }

        /// How many samples were given since the output was started or last flushed.
        var enqueuedSampleCount: Int { state.withLock { $0.enqueuedSampleCount } }
        var isStarted: Bool { state.withLock { $0.start != nil } }
        var startCount: Int { state.withLock { $0.startCount } }
        var flushCount: Int { state.withLock { $0.flushCount } }
    }

    /// Whether the test's displays sleep.
    private final class Displays: Sendable {
        let areAsleep = Mutex(false)
    }

    @MainActor private struct Overlay {
        let controller: TimelineViewController
        let window: NSWindow
        let player: SoundPlayer
        let output: ClockOutput
        let clock: TestClock
        let displays: Displays
        /// Where the test's Mac says that its displays sleep and wake.
        let workspace: NotificationCenter

        /// What the display link does at a refresh shown now.
        func refresh() { controller.followPlayback(at: clock.hostTime) }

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
    private func makeOverlay(screenBreak: Bool = false) async throws -> Overlay {
        let directory = TemporaryFolder.current.appending(path: "TimelinePlaybackTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "TimelinePlaybackTests-\(UUID().uuidString)")))
        let clock = TestClock()
        let output = ClockOutput(clock: clock)
        var system = SystemSources.test(clock: clock)
        system.sound.makeSoundOutput = { output }
        let displays = Displays()
        system.screen.areDisplaysAsleep = { displays.areAsleep.withLock { $0 } }
        let workspace = system.announcements.workspace
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
        }
        // Open the timeline exactly ten minutes after its first frame, however
        // long sealing the movie takes. Its end then falls on a whole pixel.
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        for secondsAgo in [600.0, 400, 200, 5] {
            pipeline.submit(CaptureSample(
                pixelBuffer: TestImages.pixelBuffer(lines: ["\(Int(secondsAgo)) seconds ago"]), displayID: 1,
                date: now.addingTimeInterval(-secondsAgo)
            ))
        }
        await pipeline.seal()
        await indexer.drain()

        if screenBreak {
            _ = try await library.insert(SpanRecord(
                kind: SpanRecord.unavailableKind, deviceID: 1, startDate: now - 397, endDate: now - 204, resolution: 0,
                identifier: RecordingSwitch.screen.logIdentifier, value: #"{"reason":"turnedOff"}"#, source: "test"
            ))
        }
        let controller = TimelineViewController(
            services: services, toasts: ToastPresenter(motion: .test, display: { nil }, orderIn: { _ in }), wallTime: { now }
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1920, height: 1080), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1920, height: 1080))
        controller.view.layoutSubtreeIfNeeded()
        await controller.prepare(on: nil, opening: .present)
        try #require(controller.view.descendants(ofType: TimelineStripView.self).first).scroll(byPoints: -400 * 8)
        return Overlay(
            controller: controller, window: window, player: services.playback, output: output, clock: clock, displays: displays,
            workspace: workspace
        )
    }

    /// A sample of sound, in seconds of the timeline: where the sound is can be told no closer.
    private static let sample = 1 / Double(SoundTrack.sampleRate)

    /// Waits until `condition` holds, with a refresh before each look. The wait is for work
    /// to get done, which takes as long as the Mac lets it; the test's time limit ends a
    /// wait for what never happens.
    private func wait(_ overlay: Overlay, until condition: () -> Bool) async throws {
        while true {
            overlay.refresh()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Waits until the commands sent to the player so far have been performed.
    private func performed(_ overlay: Overlay) async {
        await overlay.player.performed()
    }

    /// Has the player's loop turn until it has stopped the output, which it does once the
    /// sound let go of has faded out. The test's output has nothing waiting after a flush.
    private func stopped(_ overlay: Overlay) async {
        await performed(overlay)
        for _ in 0..<SoundPlayer.turnsBeforeStop { await overlay.player.turn() }
        #expect(!overlay.output.isStarted)
    }

    /// Moves the clock on by `duration`, a hop of the player's turns at a time, with a
    /// refresh after each. While sound plays, each hop waits until the player has made the
    /// sound `lead` ahead, as it does in time on a Mac that is not busy: the output never
    /// waits for it, so what is heard is exactly the time that passed.
    /// - Parameters:
    ///   - soundLength: How many samples the sound has from where it began to where playing
    ///     stops, when that is less than the time moved through.
    ///   - condition: Stops moving the clock once this holds.
    private func advance(
        _ overlay: Overlay, by duration: Duration, soundLength: Int = .max, until condition: () -> Bool = { false }
    ) async throws {
        let step = Duration.milliseconds(10)
        let lead = Int(SoundPlayer.lead * Double(SoundTrack.sampleRate))
        var passed = Duration.zero
        while passed < duration {
            // What the condition waits for can happen while the player is waited for, as
            // the main actor runs meanwhile: the clock moves no further then.
            try await wait(overlay) {
                if condition() { return true }
                guard overlay.player.playing(at: overlay.clock.hostTime) != nil else { return true }
                let heard = Int(overlay.output.heardSampleCount(at: overlay.clock.hostTime))
                return overlay.output.enqueuedSampleCount >= min(heard + lead, soundLength)
            }
            if condition() { return }
            await overlay.clock.advance(by: min(step, duration - passed))
            passed += min(step, duration - passed)
            overlay.refresh()
        }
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
        await performed(overlay)
        #expect(overlay.output.isStarted)
        // A second of the recording in a second of the clock.
        try await advance(overlay, by: .seconds(1))
        #expect(abs(overlay.strip.playheadOffset - (origin + 1)) <= Self.sample)

        // Space is the same switch.
        let space = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        #expect(overlay.controller.performKey(with: space))
        #expect(button.accessibilityLabel() == "Play")
        await stopped(overlay)
        #expect(!overlay.controller.isFollowingPlayback)
        // Refreshes later on find the timeline where the sound left it.
        let paused = overlay.strip.playheadOffset
        for later in stride(from: 0.01, through: 0.2, by: 0.01) {
            overlay.controller.followPlayback(at: overlay.clock.hostTime + later)
        }
        #expect(overlay.strip.playheadOffset == paused)
    }

    @Test(.timeLimit(.minutes(1))) func spacePressesTheFocusedButtonInsteadOfPlaying() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        let pressed = Pressed()
        let button = NSButton(title: "", target: pressed, action: #selector(Pressed.press))
        button.bezelStyle = .glass
        overlay.controller.view.addSubview(button)
        #expect(overlay.window.makeFirstResponder(button))
        let space = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        #expect(overlay.controller.performKey(with: space))
        #expect(pressed.count == 1)
        #expect(!overlay.output.isStarted)
    }

    @MainActor private final class Pressed: NSObject {
        private(set) var count = 0
        @objc func press() { count += 1 }
    }

    @Test(.timeLimit(.minutes(1))) func theOverlayStopsPlayingWhenItClosesAndOpensSilent() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        let button = try #require(overlay.playButton)
        button.performClick(nil)
        await performed(overlay)
        #expect(overlay.output.isStarted)

        #expect(overlay.controller.isFollowingPlayback)
        overlay.controller.willClose(animated: true)
        #expect(button.accessibilityLabel() == "Play")
        #expect(!overlay.controller.isFollowingPlayback)
        await stopped(overlay)

        // Whatever opening the overlay asked of the player has been done.
        await overlay.controller.prepare(on: nil, opening: .resumed)
        await performed(overlay)
        #expect(!overlay.output.isStarted)
        #expect(overlay.output.startCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aJumpWhilePlayingPlaysOnFromThere() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try #require(overlay.playButton).performClick(nil)
        await performed(overlay)
        try await advance(overlay, by: .milliseconds(300))
        // Two hundred seconds back, at once.
        let origin = overlay.strip.playheadOffset
        overlay.strip.scroll(byPoints: -200 * 8)
        let landed = overlay.strip.playheadOffset
        #expect(abs((origin - landed) - 200) < 1e-6)
        // Until the player has begun the sound from there, the sound before does not move
        // the timeline back.
        overlay.refresh()
        #expect(overlay.strip.playheadOffset == landed)
        // The sound goes on from the new place, at the speed of the clock.
        await performed(overlay)
        #expect(overlay.output.flushCount == 1)
        try await advance(overlay, by: .milliseconds(500))
        #expect(abs(overlay.strip.playheadOffset - (landed + 0.5)) <= Self.sample)
    }

    @Test(.timeLimit(.minutes(1))) func aScreenJumpWhilePlayingPlaysOnFromThePicture() async throws {
        let overlay = try await makeOverlay(screenBreak: true)
        defer { overlay.close() }
        overlay.controller.show(overlay.strip.layout.end - 310)
        await overlay.controller.settle()
        let button = try #require(overlay.controller.view.descendants(ofType: NSButton.self).first {
            $0.accessibilityLabel() == "Next Screen Recording"
        })
        try #require(overlay.playButton).performClick(nil)
        await performed(overlay)
        button.performClick(nil)
        await overlay.controller.settle()
        let landing = overlay.strip.playheadOffset
        #expect(overlay.controller.shownPicture?.frame.date == overlay.strip.layout.clockDate(at: landing))
        await performed(overlay)
        #expect(overlay.output.flushCount == 1)
        try await advance(overlay, by: .milliseconds(500))
        #expect(abs(overlay.strip.playheadOffset - (landing + 0.5)) <= Self.sample)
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
        await performed(overlay)
        try await advance(overlay, by: .milliseconds(300))
        let origin = overlay.strip.playheadOffset

        // A gesture: the scroll view says when it begins and, after its momentum, when it has ended.
        let scrollView = overlay.strip.scrollView
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        for _ in 0..<10 { scroll(overlay.strip, bySeconds: -10) }
        let landed = overlay.strip.playheadOffset
        #expect(abs((origin - landed) - 100) < 1e-6)
        // What waited in the output was let go of, once, and the output stays open.
        await performed(overlay)
        #expect(overlay.output.flushCount == 1)
        #expect(overlay.output.isStarted)
        // While the gesture goes on, however long, the sound does not move the timeline.
        #expect(!overlay.controller.isFollowingPlayback)
        try await advance(overlay, by: .milliseconds(400))
        #expect(overlay.strip.playheadOffset == landed)
        #expect(overlay.output.flushCount == 1)

        // The gesture ends: the sound goes on from where the scroll view says.
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        await performed(overlay)
        #expect(overlay.output.flushCount == 2)
        #expect(overlay.output.startCount == 1)
        try await advance(overlay, by: .milliseconds(500))
        #expect(abs(overlay.strip.playheadOffset - (landed + 0.5)) <= Self.sample)
    }

    @Test(.timeLimit(.minutes(1))) func aMovementWhoseEndNothingAnnouncesIsOverWhenNoneFollows() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try #require(overlay.playButton).performClick(nil)
        await performed(overlay)
        let origin = overlay.strip.playheadOffset
        // A wheel that turns in steps: positions change, and no gesture is announced.
        var lastMovement = overlay.clock.hostTime
        for _ in 0..<5 {
            scroll(overlay.strip, bySeconds: -10)
            lastMovement = overlay.clock.hostTime
            try await advance(overlay, by: .milliseconds(30))
        }
        let landed = overlay.strip.playheadOffset
        #expect(abs((origin - landed) - 50) < 1e-6)
        #expect(!overlay.controller.isFollowingPlayback)
        // The movement is over when none has followed for 150 ms of the clock.
        try await advance(overlay, by: .milliseconds(110))
        #expect(!overlay.controller.isFollowingPlayback)
        try await advance(overlay, by: .seconds(1)) { overlay.controller.isFollowingPlayback }
        #expect(overlay.controller.isFollowingPlayback)
        #expect(overlay.clock.hostTime - lastMovement >= 0.15)
        // The sound goes on from where the timeline rests. The rest may come while the
        // clock moves on, before the player has read the sound from there, so the timeline
        // is checked against what the output has heard since, not against the clock.
        await performed(overlay)
        #expect(overlay.output.startCount == 1)
        try await advance(overlay, by: .milliseconds(500))
        let heard = overlay.output.heardSampleCount(at: overlay.clock.hostTime) / Double(SoundTrack.sampleRate)
        #expect(heard >= 0.5 - SoundPlayer.lead)
        #expect(abs(overlay.strip.playheadOffset - (landed + heard)) <= Self.sample)
    }

    // MARK: The timeline at each refresh

    @Test(.timeLimit(.minutes(1))) func atEachRefreshTheTimelineIsWhereTheOutputsClockSaysTheSoundIs() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        let clip = overlay.strip.scrollView.contentView
        let origin = clip.bounds.minX
        try #require(overlay.playButton).performClick(nil)
        #expect(overlay.controller.isFollowingPlayback)
        await performed(overlay)
        // The player makes the sound ahead before the clock moves.
        try await advance(overlay, by: .milliseconds(10))

        // Refreshes 4 ms apart, within the sound made ahead: at eight points a second,
        // 1/32 of a point each.
        let start = overlay.clock.hostTime
        var positions: [CGFloat] = []
        for index in 1...10 {
            let time = start + Double(index) * 0.004
            overlay.controller.followPlayback(at: time)
            // The position is that of the moment heard, to the sample the sound began at.
            let expected = origin + (0.01 + Double(index) * 0.004) * 8
            #expect(abs(clip.bounds.minX - expected) <= 8 * Self.sample)
            positions.append(clip.bounds.minX)
        }
        // Each refresh moves the timeline, by the part of a point the sound has gone on.
        #expect(zip(positions, positions.dropFirst()).allSatisfy { $1 > $0 && $1 - $0 < 1 })
        #expect(positions.contains { $0 != $0.rounded() && $0 * 2 != ($0 * 2).rounded() })

        // A refresh for a time that has passed puts the timeline where the sound was then:
        // the position comes from the clock alone, not from the refreshes before.
        let time = overlay.clock.hostTime + 0.02
        overlay.controller.followPlayback(at: time)
        let position = clip.bounds.minX
        try await advance(overlay, by: .milliseconds(30))
        overlay.controller.followPlayback(at: time)
        #expect(clip.bounds.minX == position)
    }

    @Test(.timeLimit(.minutes(1))) func noRefreshMovesTheTimelineOnceTheUserHasTakenHoldOfIt() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try #require(overlay.playButton).performClick(nil)
        await performed(overlay)
        try await advance(overlay, by: .milliseconds(200))
        #expect(overlay.controller.isFollowingPlayback)

        // Fingers come down: the gesture begins before the timeline has moved, and from
        // then on no refresh writes its position.
        let scrollView = overlay.strip.scrollView
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        #expect(!overlay.controller.isFollowingPlayback)
        let held = overlay.strip.playheadOffset
        try await advance(overlay, by: .milliseconds(100))
        #expect(overlay.strip.playheadOffset == held)
        // The scroll moves the timeline, and each position is the scroll view's own.
        for step in 1...5 {
            scroll(overlay.strip, bySeconds: -2)
            overlay.refresh()
            #expect(abs(overlay.strip.playheadOffset - (held - 2 * Double(step))) < 1e-6)
        }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        #expect(overlay.controller.isFollowingPlayback)
        let landed = overlay.strip.playheadOffset
        // Until the player has begun the sound from here, the sound it played before
        // does not move the timeline back.
        overlay.refresh()
        #expect(overlay.strip.playheadOffset == landed)
        await performed(overlay)
        try await advance(overlay, by: .milliseconds(300))
        #expect(abs(overlay.strip.playheadOffset - (landed + 0.3)) <= Self.sample)
    }

    @Test(.timeLimit(.minutes(1))) func theDisplayLinkRunsOnlyWhileSoundMovesTheTimeline() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        let button = try #require(overlay.playButton)
        #expect(!overlay.controller.isFollowingPlayback)
        button.performClick(nil)
        #expect(overlay.controller.isFollowingPlayback)
        await performed(overlay)

        // Pause, and Play again.
        button.performClick(nil)
        #expect(!overlay.controller.isFollowingPlayback)
        button.performClick(nil)
        #expect(overlay.controller.isFollowingPlayback)
        await performed(overlay)

        // A scroll whose end nothing announces: it stops with the first movement and
        // runs again when none has followed for a moment.
        scroll(overlay.strip, bySeconds: -10)
        #expect(!overlay.controller.isFollowingPlayback)
        try await advance(overlay, by: .seconds(1)) { overlay.controller.isFollowingPlayback }
        #expect(overlay.controller.isFollowingPlayback)

        // A zoom, here by Option-scrolling.
        let cgEvent = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 10, wheel2: 0, wheel3: 0))
        cgEvent.flags = .maskAlternate
        #expect(overlay.controller.handleGesture(try #require(NSEvent(cgEvent: cgEvent))))
        #expect(!overlay.controller.isFollowingPlayback)
        try await advance(overlay, by: .seconds(1)) { overlay.controller.isFollowingPlayback }
        #expect(overlay.controller.isFollowingPlayback)

        // The displays sleep: the sound plays on, and nothing is drawn for nobody. When
        // they wake, the timeline is where the sound has come to meanwhile.
        await performed(overlay)
        try await advance(overlay, by: .milliseconds(100))
        let asleep = overlay.strip.playheadOffset
        overlay.displays.areAsleep.withLock { $0 = true }
        overlay.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        #expect(!overlay.controller.isFollowingPlayback)
        try await advance(overlay, by: .milliseconds(300))
        #expect(overlay.strip.playheadOffset == asleep)
        #expect(overlay.output.isStarted)
        overlay.displays.areAsleep.withLock { $0 = false }
        overlay.workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(overlay.controller.isFollowingPlayback)
        overlay.refresh()
        #expect(abs(overlay.strip.playheadOffset - (asleep + 0.3)) <= Self.sample)

        // The overlay closes.
        overlay.controller.willClose(animated: true)
        #expect(!overlay.controller.isFollowingPlayback)
    }

    @Test(.timeLimit(.minutes(1))) func atTheEndOfTheTimelinePlayTurnsOff() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        // One second before the end of the timeline.
        overlay.strip.scroll(byPoints: 399 * 8)
        let origin = overlay.strip.playheadOffset
        let layout = overlay.strip.layout
        try #require(layout.duration - origin == 1)
        let soundLength = Int(PlaybackTime.sample(at: layout.date(at: layout.duration)).rounded())
            - Int(PlaybackTime.sample(at: layout.date(at: origin)).rounded())
        let button = try #require(overlay.playButton)
        button.performClick(nil)
        #expect(overlay.controller.isFollowingPlayback)
        await performed(overlay)
        // The timeline goes on at the speed of the clock to its end, and rests there.
        try await advance(overlay, by: .milliseconds(990), soundLength: soundLength)
        #expect(overlay.controller.isFollowingPlayback)
        try await advance(overlay, by: .milliseconds(20), soundLength: soundLength)
        #expect(!overlay.controller.isFollowingPlayback)
        #expect(abs(overlay.strip.playheadOffset - (origin + 1)) <= Self.sample)
        #expect(overlay.strip.playheadOffset == overlay.strip.layout.duration)
        // Nothing more can be heard: Play is off, and moving the timeline plays nothing.
        #expect(button.accessibilityLabel() == "Play")
        overlay.strip.scroll(byPoints: -100 * 8)
        #expect(!overlay.controller.isFollowingPlayback)
        // Play at the end of the timeline, where nothing can be heard, turns off at once.
        overlay.strip.scroll(byPoints: 200 * 8)
        button.performClick(nil)
        #expect(button.accessibilityLabel() == "Play")
        #expect(!overlay.controller.isFollowingPlayback)
    }
}
