import AppKit
import Testing
@testable import App

/// What the overlay shows the moment it comes on screen. Everything `prepare` changes is
/// done when it returns, with nothing still on its way: the window is ordered in after it,
/// so whatever is left to change would change in front of the user.
@MainActor @Suite(.temporaryFolder) struct TimelineOpeningTests {
    /// A timeline of a white screen 10 to 3 minutes ago and a black one 5 seconds ago, each
    /// of 1920 × 1080 pixels at 1 pixel per point unless said otherwise, in one window, so there is no pause between them; and the overlay's contents in a
    /// window that is never shown.
    @MainActor private struct Overlay {
        let controller: TimelineViewController
        let library: Library
        let window: NSWindow
        /// The time the frames are counted back from.
        let recordedAt: Date
        /// The clock the overlay waits on, which moves only when the test moves it.
        let clock: TestClock
        var strip: TimelineStripView { controller.view.descendants(ofType: TimelineStripView.self)[0] }
        var frameView: FrameView { controller.view.descendants(ofType: FrameView.self)[0] }
        var edge: TimelineEdgeEffectView { controller.view.descendants(ofType: TimelineEdgeEffectView.self)[0] }
        /// The appearance of each glass button that floats over the picture near the screen's
        /// bottom edge, the search panel's own aside.
        var buttonAppearances: [NSAppearance.Name?] {
            var found: [NSAppearance.Name?] = []
            func visit(_ view: NSView) {
                if view is SearchPanelView { return }
                if let button = view as? NSButton, button.bezelStyle == .glass, !button.isHiddenOrHasHiddenAncestor {
                    found.append(button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]))
                }
                view.subviews.forEach(visit)
            }
            visit(controller.view)
            return found
        }

        /// Lays the overlay out and draws it, as its window does on screen. Some views
        /// change only then: the search panel's glass takes a new tone at its next layout.
        func draw() {
            controller.view.layoutSubtreeIfNeeded()
            controller.view.displayIfNeeded()
        }

        /// Every layer in the overlay with an animation attached, by the class of its view,
        /// once the overlay is drawn as ordering its window in does: what is listed would
        /// still change on screen.
        var animatedLayers: [String] {
            draw()
            var found: [String] = []
            func visit(_ view: NSView) {
                if let keys = view.layer?.animationKeys(), !keys.isEmpty {
                    found.append("\(type(of: view)): \(keys.joined(separator: ", "))")
                }
                view.subviews.forEach(visit)
            }
            visit(controller.view)
            return found
        }

        func close() {
            controller.willClose(animated: true)
            // AppKit keeps a window that held a button; without its views it holds nothing.
            window.contentView = NSView()
            window.close()
        }
    }

    /// The default zoom, in points per second.
    private static let pointsPerSecond: CGFloat = 8

    /// - Parameter orderIn: Takes each toast's window as it is shown.
    private func makeOverlay(orderIn: @escaping (NSWindow) -> Void = { _ in }) async throws -> Overlay {
        let directory = TemporaryFolder.current.appending(path: "TimelineOpeningTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "TimelineOpeningTests-\(UUID().uuidString)")))
        let clock = TestClock()
        let services = await AppServices(
            preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test(clock: clock)
        )
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
        }
        let now = Date()
        for secondsAgo in [600.0, 400, 200] {
            pipeline.submit(CaptureSample(
                pixelBuffer: TestImages.pixelBuffer(lines: ["\(Int(secondsAgo)) seconds ago"]),
                displayID: 1, date: now.addingTimeInterval(-secondsAgo), scale: 1
            ))
        }
        pipeline.submit(CaptureSample(
            pixelBuffer: TestImages.pixelBuffer { context in
                context.setFillColor(.black)
                context.fill(CGRect(x: 0, y: 0, width: 1920, height: 1080))
            },
            displayID: 1, date: now.addingTimeInterval(-5), scale: 1
        ))
        await pipeline.seal()
        await indexer.drain()

        let controller = TimelineViewController(services: services, toasts: ToastPresenter(motion: .test, display: { nil }, orderIn: orderIn))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1920, height: 1080), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1920, height: 1080))
        controller.view.layoutSubtreeIfNeeded()
        return Overlay(controller: controller, library: library, window: window, recordedAt: now, clock: clock)
    }

    /// Opens the overlay and moves it to the white screen 400 seconds ago, as the user would
    /// before closing it, and draws it there, as it is on screen.
    private func openAtAnOldMoment(_ overlay: Overlay) async throws {
        await overlay.controller.prepare(on: nil, opening: .present)
        overlay.strip.scroll(byPoints: -400 * Self.pointsPerSecond)
        // The picture comes when it has been read from its chunk; the test's time limit ends a
        // wait for one that never comes.
        while overlay.controller.currentFrame == nil { try await Task.sleep(for: .milliseconds(10)) }
        overlay.draw()
    }

    /// A finger on a touch screen reaches only the gesture recognizers of the view it lands on
    /// and of that view's superviews. So that a swipe from anywhere scrolls the timeline and a
    /// pinch zooms it, everything in the overlay but the search panel is inside the timeline's
    /// scroll view, which has the pinch for touches only; a click still goes to the view under it.
    @Test(.timeLimit(.minutes(1))) func everythingButTheSearchPanelIsInTheScrollViewThatTouchScrolls() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try await openAtAnOldMoment(overlay)
        let view = overlay.controller.view
        let scrollView = overlay.strip.scrollView
        #expect(scrollView.frame == view.bounds)
        #expect(overlay.strip.frame.width == scrollView.frame.width)
        let beside = view.subviews.filter { $0 !== scrollView }
        #expect(beside.count == 1)
        #expect(beside.first is SearchPanelView)
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        #expect(overlay.strip.isDescendant(of: scrollView))
        #expect(overlay.frameView.isDescendant(of: scrollView))
        let button = try #require(descendants(of: view).compactMap { $0 as? ProgressButton }.first)
        #expect(button.isDescendant(of: scrollView))
        let hit = try #require(view.hitTest(button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: view.superview)))
        #expect(hit === button || hit.isDescendant(of: button))

        let pinches = scrollView.gestureRecognizers.compactMap { $0 as? NSMagnificationGestureRecognizer }.filter { $0.target === overlay.controller }
        #expect(pinches.count == 1)
        #expect(pinches.first?.allowedTouchTypes == .direct)

        // The moment shown stays as the overlay changes size with its display.
        let offset = overlay.strip.playheadOffset
        view.setFrameSize(NSSize(width: 1440, height: 900))
        view.layoutSubtreeIfNeeded()
        #expect(scrollView.frame.width == 1440)
        #expect(scrollView.ground.frame == view.bounds)
        #expect(abs(overlay.strip.playheadOffset - offset) < 0.01)
    }

    /// The Highlight Text toggle, on, shows its progress indicator while the text of the
    /// picture shown is on its way, through a move to another moment, and its symbol once the
    /// reading has ended; off, it shows its symbol.
    @Test(.timeLimit(.minutes(2))) func theHighlightTextToggleSpinsUntilThePicturesTextIsRead() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try await openAtAnOldMoment(overlay)
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        let button = try #require(descendants(of: overlay.controller.view).compactMap { $0 as? ProgressButton }.first)
        let frameView = overlay.frameView
        #expect(button.isEnabled)
        #expect(!button.isShowingProgress)

        button.performClick(nil)
        #expect(button.state == .on)
        #expect(button.isShowingProgress == frameView.isTextPending)

        // Another moment's picture: its text is on its way, whatever became of the first's.
        // Its reading waits on the overlay's clock, so it stays on its way until the test
        // moves the clock, however long the picture took to come.
        let first = frameView.image
        overlay.strip.scroll(byPoints: 200 * Self.pointsPerSecond)
        while frameView.image === first { try await Task.sleep(for: .milliseconds(10)) }
        #expect(frameView.isTextPending)
        #expect(button.isShowingProgress)

        while frameView.isTextPending {
            await overlay.clock.advance(by: FrameView.readingDelay)
            await frameView.settled()
        }
        #expect(!button.isShowingProgress)
        #expect(button.accessibilityValueDescription() == nil)

        // Off while a picture's text is on its way: the symbol.
        let second = frameView.image
        overlay.strip.scroll(byPoints: -200 * Self.pointsPerSecond)
        while frameView.image === second { try await Task.sleep(for: .milliseconds(10)) }
        #expect(frameView.isTextPending)
        #expect(button.isShowingProgress)
        button.performClick(nil)
        #expect(button.state == .off)
        #expect(!button.isShowingProgress)
    }

    /// Highlight Text, on, says briefly over the picture what its reading came to when it made
    /// no text selectable, once for each picture, in the words VoiceOver says it in; turned
    /// off and on again, it says it again.
    @Test(.timeLimit(.minutes(2))) func highlightTextSaysWhenItFoundNoText() async throws {
        var shown: [NSWindow] = []
        let overlay = try await makeOverlay(orderIn: { shown.append($0) })
        defer { overlay.close() }
        try await openAtAnOldMoment(overlay)
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        func titles() -> [String] { shown.map { descendants(of: $0.contentView!).compactMap { ($0 as? NSTextField)?.stringValue }.joined() } }
        let button = try #require(descendants(of: overlay.controller.view).compactMap { $0 as? ProgressButton }.first)
        let frameView = overlay.frameView
        button.performClick(nil)
        // The test's reader finds no text in any picture.
        while frameView.isTextPending {
            await overlay.clock.advance(by: FrameView.readingDelay)
            await frameView.settled()
        }
        #expect(frameView.readingResult == .noText)
        #expect(titles() == ["No Text Found"])
        #expect(frameView.accessibilityValue() as? String == "No Text Found")
        // Told once for the reading, however often its state is told again.
        frameView.onTextPendingChange?()
        frameView.onTextPendingChange?()
        #expect(titles().count == 1)
        button.performClick(nil)
        button.performClick(nil)
        #expect(titles() == ["No Text Found", "No Text Found"])
    }

    /// A reading that ends while the timeline is at Now, where no picture shows, is not told
    /// over the present, nor on the way back before the moment's picture shows.
    @Test(.timeLimit(.minutes(2))) func highlightTextSaysNothingAtNow() async throws {
        var shown: [NSWindow] = []
        let overlay = try await makeOverlay(orderIn: { shown.append($0) })
        defer { overlay.close() }
        try await openAtAnOldMoment(overlay)
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        let button = try #require(descendants(of: overlay.controller.view).compactMap { $0 as? ProgressButton }.first)
        let frameView = overlay.frameView
        button.performClick(nil)
        #expect(frameView.isTextPending)
        overlay.strip.scroll(byPoints: 1_000_000)
        #expect(!button.isEnabled)
        while frameView.isTextPending {
            await overlay.clock.advance(by: FrameView.readingDelay)
            await frameView.settled()
        }
        frameView.onTextPendingChange?()
        #expect(shown.isEmpty)
        // Nor on the way back, while the picture shown is still the one from before: what its
        // reading came to is told once the moment's picture shows and is read.
        overlay.strip.scroll(byPoints: -400 * Self.pointsPerSecond)
        #expect(button.isEnabled && shown.isEmpty)
        while overlay.controller.currentFrame == nil { try await Task.sleep(for: .milliseconds(10)) }
        while frameView.isTextPending {
            await overlay.clock.advance(by: FrameView.readingDelay)
            await frameView.settled()
        }
        #expect(shown.count == 1)
    }

    /// "Delete Recordings…" asks for a period about the moment shown. Cancel changes nothing;
    /// Delete takes the picture shown and leaves a break on the timeline.
    @Test(.timeLimit(.minutes(1))) func aPeriodIsDeletedFromTheTimeline() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        let controller = overlay.controller
        let moment = overlay.recordedAt.addingTimeInterval(-390)
        await controller.prepare(on: nil, opening: .moment(moment))
        controller.didOpen(isVisible: false)
        let shown = try #require(controller.currentFrame)
        var answers = [NSApplication.ModalResponse.alertSecondButtonReturn, .alertFirstButtonReturn]
        var asked: [NSAlert] = []
        controller.ask = {
            asked.append($0)
            return answers.removeFirst()
        }
        func choose() throws {
            let menu = controller.moreMenu()
            menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "Delete Recordings…" }))
        }
        try choose()
        while asked.count < 1 { await Task.yield() }
        await Task.yield()
        #expect(try await overlay.library.pendingDeletions().isEmpty)
        #expect(controller.currentFrame == shown)

        // Sound read ahead does not play on once its recording is deleted.
        let play = try #require(controller.view.descendants(ofType: NSButton.self).first { $0.accessibilityLabel() == "Play" })
        play.performClick(nil)
        #expect(play.accessibilityLabel() == "Pause")
        try choose()
        while try await overlay.library.frame(id: shown.id) != nil { try await Task.sleep(for: .milliseconds(10)) }
        while controller.currentFrame == shown { try await Task.sleep(for: .milliseconds(10)) }
        #expect(asked.count == 2)
        #expect(play.accessibilityLabel() == "Play")
        #expect(try await !overlay.library.deletedPeriods().isEmpty)
    }

    /// Changing the presentation keeps the recording for Copy Image, even upon reopening.
    @Test(.timeLimit(.minutes(1))) func cinemaModeFollowsTheRecordingAndLeavesTheDesktopAlone() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        let controller = overlay.controller
        let moment = overlay.recordedAt.addingTimeInterval(-390)
        await controller.prepare(on: nil, opening: .moment(moment))
        let picture = try #require(controller.shownPicture?.image)

        func toggle(from state: NSControl.StateValue) throws {
            let menu = controller.moreMenu()
            let index = try #require(menu.items.firstIndex { $0.title == "Cinema Mode" })
            #expect(menu.items[index].state == state)
            #expect(menu.items[index].isEnabled)
            menu.performActionForItem(at: index)
            overlay.draw()
        }

        try toggle(from: .off)
        #expect(controller.shownPicture?.image === picture)
        controller.willClose(animated: true)
        await controller.prepare(on: nil, opening: .present)
        #expect(overlay.frameView.alphaValue == 0)
        #expect(controller.shownPicture == nil)
        #expect(controller.moreMenu().item(withTitle: "Cinema Mode")?.state == .on)
        controller.willClose(animated: true)
        await controller.prepare(on: nil, opening: .moment(moment))
        #expect(overlay.frameView.alphaValue == 1)
        #expect(overlay.animatedLayers.isEmpty)
        try toggle(from: .on)
    }

    /// Closed on an old moment and opened again after the reset delay, the overlay starts
    /// over at the present. When it is ordered in, the old picture is neither shown nor
    /// fading out.
    @Test(.timeLimit(.minutes(1))) func openingAfterTheResetDelayShowsThePresentFromTheFirstFrame() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try await openAtAnOldMoment(overlay)
        let oldPicture = overlay.frameView.image
        overlay.controller.willClose(animated: true)

        await overlay.controller.prepare(on: nil, opening: .present)
        #expect(overlay.controller.currentFrame == nil)
        #expect(overlay.frameView.image == nil || overlay.frameView.image !== oldPicture)
        #expect(overlay.frameView.alphaValue == 0)
        #expect(overlay.animatedLayers == [])
    }

    /// Opened again within the reset delay, the overlay is as it was left, at once.
    @Test(.timeLimit(.minutes(1))) func resumingShowsTheMomentLeftFromTheFirstFrame() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        try await openAtAnOldMoment(overlay)
        let frame = overlay.controller.currentFrame
        let picture = overlay.frameView.image
        overlay.controller.willClose(animated: true)

        await overlay.controller.prepare(on: nil, opening: .resumed)
        #expect(overlay.controller.currentFrame?.id == frame?.id)
        #expect(overlay.frameView.image === picture)
        #expect(overlay.frameView.alphaValue == 1)
        #expect(overlay.animatedLayers == [])
    }

    /// Opened by the scroll gesture, the overlay starts at the present and has already
    /// scrolled back by the gesture's distance, with that moment's picture shown, when it
    /// is ordered in.
    @Test(.timeLimit(.minutes(1))) func openingByScrollingShowsTheMomentScrolledToFromTheFirstFrame() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        overlay.draw()
        overlay.controller.willClose(animated: true)

        // 100 seconds back from the present: the white screen of 200 seconds ago.
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: Int32(100 * Self.pointsPerSecond), wheel3: 0))
        let initial = try #require(NSEvent(cgEvent: wheel))
        await overlay.controller.prepare(on: nil, opening: .present) { [initial] }
        let frame = try #require(overlay.controller.currentFrame)
        #expect(abs(frame.date.timeIntervalSince(overlay.recordedAt) + 200) < 5)
        #expect(overlay.frameView.image != nil)
        #expect(overlay.frameView.alphaValue == 1)
        #expect(overlay.animatedLayers == [])
    }

    /// Opened by a link, the overlay shows the moment the link names, with that moment's
    /// picture and without the search, when it is ordered in.
    @Test(.timeLimit(.minutes(1))) func openingAtAMomentShowsThatMomentFromTheFirstFrame() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        // The white screen of 400 seconds ago, a little after its frame.
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.recordedAt.addingTimeInterval(-390)))
        let frame = try #require(overlay.controller.currentFrame)
        #expect(abs(frame.date.timeIntervalSince(overlay.recordedAt) + 400) < 1)
        #expect(overlay.frameView.image != nil)
        #expect(overlay.frameView.alphaValue == 1)
        #expect(overlay.animatedLayers == [])
    }

    /// Each glass control takes the light or the dark appearance from the view under it
    /// that follows the brightness there, each for itself, and each tone view lies exactly
    /// under its control.
    @Test(.timeLimit(.minutes(1))) func eachGroupOfControlsTakesTheSideOfWhatIsUnderIt() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.recordedAt.addingTimeInterval(-390)))
        let root = overlay.controller.view
        root.layoutSubtreeIfNeeded()
        let tones = root.descendants(ofType: BackdropToneView.self)
        func buttons(in view: NSView) -> [NSButton] { ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        let glass = buttons(in: root).filter { $0.bezelStyle == .glass && !$0.isHiddenOrHasHiddenAncestor }
        let play = try #require(glass.first { $0.accessibilityLabel() == "Play" })
        let more = try #require(glass.first { $0.accessibilityLabel() == "More" })
        func tone(under button: NSButton) throws -> BackdropToneView {
            let frame = root.convert(button.bounds, from: button)
            return try #require(tones.first { root.convert($0.bounds, from: $0).contains(frame) })
        }
        // Nothing is measured off screen: all start dark.
        #expect(overlay.buttonAppearances.allSatisfy { $0 == .darkAqua })
        try tone(under: play).adapt(toBrightness: 0.9)
        #expect(play.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua)
        #expect(more.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        try tone(under: play).adapt(toBrightness: 0.5)
        #expect(play.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua)
        try tone(under: play).adapt(toBrightness: 0.1)
        #expect(play.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }

    /// The edge under the timeline turns light or dark by the brightness the system
    /// measures under it, and the timeline's ticks are drawn to match.
    @Test(.timeLimit(.minutes(1))) func theTimelineIsDrawnForTheEdgeItStandsOn() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        #expect(!overlay.edge.isLight)
        #expect(overlay.strip.appearance?.name == .darkAqua)
        overlay.edge.adapt(toBrightness: 0.9)
        #expect(overlay.edge.isLight)
        #expect(overlay.strip.appearance?.name == .aqua)
        overlay.edge.adapt(toBrightness: 0.5)
        #expect(overlay.strip.appearance?.name == .aqua)
        overlay.edge.adapt(toBrightness: 0.1)
        #expect(!overlay.edge.isLight)
        #expect(overlay.strip.appearance?.name == .darkAqua)
    }

    /// The time is the middle of the row of controls. Play stands at its left and the way
    /// back to the present at its right, each the same space from it, of one size and on its
    /// line.
    @Test(.timeLimit(.minutes(1))) func playStandsAtTheLeftOfTheTime() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        overlay.strip.scroll(byPoints: -400 * Self.pointsPerSecond)
        while overlay.controller.currentFrame == nil { try await Task.sleep(for: .milliseconds(10)) }
        overlay.draw()

        func buttons(in view: NSView) -> [NSButton] { ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        let glass = buttons(in: overlay.controller.view).filter { $0.bezelStyle == .glass && !$0.isHiddenOrHasHiddenAncestor }
        let play = try #require(glass.first { $0.accessibilityLabel() == "Play" })
        let back = try #require(glass.first { $0.accessibilityLabel() == "Return to Now" })
        // The time is the one button with its symbol after its title.
        let time = try #require(glass.first { $0.imagePosition == .imageTrailing })
        func frame(_ button: NSButton) -> CGRect { button.convert(button.bounds, to: overlay.controller.view) }
        // The moment under the playhead, named to the second at this zoom.
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let strip = try #require(views(in: overlay.controller.view).compactMap { $0 as? TimelineStripView }.first)
        #expect(time.title == MomentFormatter(now: Date()).string(for: strip.layout.date(at: strip.playheadOffset), toTheSecond: true))
        #expect(abs(frame(time).midX - overlay.controller.view.bounds.midX) <= 0.5)
        #expect(frame(time).minX - frame(play).maxX == 8)
        #expect(frame(back).minX - frame(time).maxX == 8)
        #expect(frame(play).size == frame(back).size && frame(play).height == frame(time).height)
        #expect(frame(play).midY == frame(time).midY && frame(back).midY == frame(time).midY)
    }

    /// In a language written from right to left the row of controls is mirrored, but what
    /// shows time and playback is not: the timeline runs from the past at the left to the
    /// present at the right, Play stays at the left of the time and the way to the present at
    /// its right, and none of their symbols is drawn mirrored.
    @Test(.timeLimit(.minutes(1))) func timeRunsLeftToRightInALanguageWrittenFromRightToLeft() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        overlay.strip.scroll(byPoints: -400 * Self.pointsPerSecond)
        while overlay.controller.currentFrame == nil { try await Task.sleep(for: .milliseconds(10)) }
        // The test host's language is written from left to right: every view that takes the
        // app's direction is given the other one, as the app's own language would give it.
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let strip = try #require(views(in: overlay.controller.view).first { $0 is TimelineStripView })
        let stripViews = Set(views(in: strip).map(ObjectIdentifier.init))
        #expect(views(in: strip).allSatisfy { $0.userInterfaceLayoutDirection == .leftToRight })
        for view in views(in: overlay.controller.view) where !stripViews.contains(ObjectIdentifier(view)) {
            view.userInterfaceLayoutDirection = .rightToLeft
        }
        let glass = views(in: overlay.controller.view).compactMap { $0 as? NSButton }.filter { $0.bezelStyle == .glass && !$0.isHiddenOrHasHiddenAncestor }
        let play = try #require(glass.first { $0.accessibilityLabel() == "Play" })
        let now = try #require(glass.first { $0.accessibilityLabel() == "Return to Now" })
        let more = try #require(glass.first { $0.accessibilityLabel() == "More" })
        let time = try #require(glass.first { $0.imagePosition == .imageTrailing })
        // Auto Layout reads which side is leading when a constraint is added. Reapply
        // the row's directional constraints alone. Each stack replaces its own.
        let row = try #require(play.superview)
        let constraints = row.constraints.filter { $0.firstAttribute == .leading || $0.firstAttribute == .trailing }
        NSLayoutConstraint.deactivate(constraints)
        NSLayoutConstraint.activate(constraints)
        overlay.draw()

        func frame(_ view: NSView) -> CGRect { view.convert(view.bounds, to: overlay.controller.view) }
        #expect(frame(more).maxX < frame(time).minX, "The row is mirrored: More stands at the left.")
        #expect(frame(time).minX - frame(play).maxX == 8)
        #expect(frame(now).minX - frame(time).maxX == 8)

        // A symbol is drawn mirrored where the system mirrors it for this direction.
        func isDrawnMirrored(_ image: NSImage?) throws -> Bool {
            let image = try #require(image)
            func pixels(_ direction: NSUserInterfaceLayoutDirection) -> Data? {
                let view = NSImageView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
                view.userInterfaceLayoutDirection = direction
                view.image = image
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                rep.map { view.cacheDisplay(in: view.bounds, to: $0) }
                return rep?.tiffRepresentation
            }
            return pixels(.leftToRight) != pixels(.rightToLeft)
        }
        for button in [play, now] {
            #expect(try !isDrawnMirrored(button.image), "\(button.accessibilityLabel() ?? "")")
        }
        #expect(try isDrawnMirrored(NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: nil)), "The check sees a mirrored symbol.")
    }
}
