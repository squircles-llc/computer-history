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
        let window: NSWindow
        /// The time the frames are counted back from.
        let recordedAt: Date
        var frameView: FrameView { controller.view.subviews.compactMap { $0 as? FrameView }[0] }
        var edge: TimelineEdgeEffectView { controller.view.subviews.compactMap { $0 as? TimelineEdgeEffectView }[0] }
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

    private func makeOverlay(newestWhiteScale: Double = 1) async throws -> Overlay {
        let directory = TemporaryFolder.current.appending(path: "TimelineOpeningTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "TimelineOpeningTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test())
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
        }
        let now = Date()
        for secondsAgo in [600.0, 400, 200] {
            pipeline.submit(CaptureSample(
                pixelBuffer: TestImages.pixelBuffer(lines: ["\(Int(secondsAgo)) seconds ago"]), displayID: 1,
                date: now.addingTimeInterval(-secondsAgo), scale: secondsAgo == 200 ? newestWhiteScale : 1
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

        let controller = TimelineViewController(services: services)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1920, height: 1080), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1920, height: 1080))
        controller.view.layoutSubtreeIfNeeded()
        return Overlay(controller: controller, window: window, recordedAt: now)
    }

    /// Opens the overlay and moves it to the white screen 400 seconds ago, as the user would
    /// before closing it, and draws it there, as it is on screen.
    private func openAtAnOldMoment(_ overlay: Overlay) async throws {
        await overlay.controller.prepare(on: nil, opening: .present)
        overlay.controller.scrub(byPoints: 400 * Self.pointsPerSecond)
        let deadline = ContinuousClock.now + .seconds(10)
        while overlay.controller.currentFrame == nil || !overlay.edge.isLight, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(overlay.controller.currentFrame != nil)
        #expect(overlay.edge.isLight)
        overlay.draw()
    }

    /// Closed on an old moment and opened again after the reset delay, the overlay starts
    /// over at the present. When it is ordered in, the old picture is neither shown nor
    /// fading out, and the controls are already matched to the present.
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
        // The newest frame, black, stands for the desktop behind the controls.
        #expect(!overlay.edge.isLight)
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
        #expect(overlay.edge.isLight)
    }

    /// Opened by the scroll gesture, the overlay starts at the present and has already
    /// scrolled back by the gesture's distance, with that moment's picture shown, when it
    /// is ordered in.
    @Test(.timeLimit(.minutes(1))) func openingByScrollingShowsTheMomentScrolledToFromTheFirstFrame() async throws {
        let overlay = try await makeOverlay()
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        #expect(!overlay.edge.isLight)
        overlay.draw()
        overlay.controller.willClose(animated: true)

        // 100 seconds back from the present: the white screen of 200 seconds ago.
        await overlay.controller.prepare(on: nil, opening: .scrolled(byPoints: 100 * Self.pointsPerSecond))
        let frame = try #require(overlay.controller.currentFrame)
        #expect(abs(frame.date.timeIntervalSince(overlay.recordedAt) + 200) < 5)
        #expect(overlay.frameView.image != nil)
        #expect(overlay.frameView.alphaValue == 1)
        #expect(overlay.animatedLayers == [])
        #expect(overlay.edge.isLight)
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
        #expect(overlay.edge.isLight)
    }

    /// A white picture of a display with 2 pixels per point is shown at half the overlay's
    /// size, in the middle, and ends well above the controls and the timeline: they are
    /// over the black around it and are dark, though the picture's bottom is white.
    @Test(.timeLimit(.minutes(1))) func controlsPastTheEndOfALightPictureAreDark() async throws {
        let overlay = try await makeOverlay(newestWhiteScale: 2)
        defer { overlay.close() }
        // The white screen of 400 seconds ago fills the overlay: everything over it is light.
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.recordedAt.addingTimeInterval(-390)))
        #expect(overlay.edge.isLight)
        #expect(overlay.buttonAppearances.count >= 6)
        #expect(overlay.buttonAppearances.map(\.?.rawValue) == overlay.buttonAppearances.map { _ in NSAppearance.Name.aqua.rawValue })
        overlay.controller.willClose(animated: true)

        // The white screen of 200 seconds ago covers the middle 960 × 540 points.
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.recordedAt.addingTimeInterval(-190)))
        let frame = try #require(overlay.controller.currentFrame)
        #expect(abs(frame.date.timeIntervalSince(overlay.recordedAt) + 200) < 1)
        #expect(!overlay.edge.isLight)
        #expect(overlay.buttonAppearances.map(\.?.rawValue) == overlay.buttonAppearances.map { _ in NSAppearance.Name.darkAqua.rawValue })
    }
}
