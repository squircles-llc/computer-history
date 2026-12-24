import AppKit
import Testing
@testable import App

/// What the overlay shows for the moment under the playhead: the picture, its outlines, the
/// time and what VoiceOver hears are of one moment, a place asked for later is never
/// overtaken by one asked for earlier, a pause shows no frame, and the controls of the row
/// keep apart.
@MainActor @Suite(.temporaryFolder) struct TimelineMomentTests {
    @MainActor private struct Overlay {
        let controller: TimelineViewController
        let window: NSWindow
        let library: Library
        let pipeline: CapturePipeline
        let services: AppServices
        let preferences: Preferences
        /// The time the frames are counted back from.
        let recordedAt: Date

        private func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        var views: [NSView] { descendants(of: controller.view) }
        var frameView: FrameView { views.compactMap { $0 as? FrameView }[0] }
        var strip: TimelineStripView { views.compactMap { $0 as? TimelineStripView }[0] }
        var zoomControl: TimelineZoomControl { views.compactMap { $0 as? TimelineZoomControl }[0] }
        var glassButtons: [NSButton] { views.compactMap { $0 as? NSButton }.filter { $0.bezelStyle == .glass } }
        /// The time button, the one glass button with its symbol after its title.
        var timeButton: NSButton { glassButtons.first { $0.imagePosition == .imageTrailing }! }
        var searchButton: NSButton { glassButtons.first { $0.action == NSSelectorFromString("expandSearch") }! }
        func button(_ label: String) -> NSButton? { glassButtons.first { $0.accessibilityLabel() == label } }

        func date(secondsAgo: TimeInterval) -> Date { recordedAt.addingTimeInterval(-secondsAgo) }

        func close() {
            controller.willClose(animated: true)
            window.contentView = NSView()
            window.close()
        }
    }

    /// One frame of a window recorded at a time.
    private struct Recorded {
        var secondsAgo: TimeInterval
        /// Frames of one window follow each other without a pause; another window starts after one.
        var window: Int64 = 1
        var picture: CVReadOnlyPixelBuffer?
    }

    /// The overlay's contents over frames recorded at the times given, in a window that is
    /// never shown. Each window is on record from its first frame to its last.
    private func makeOverlay(
        _ frames: [Recorded], width: CGFloat = 1920, system: SystemSources = .test(), wallTime: @escaping () -> Date = Date.init,
        endsAtLastFrame: Bool = false
    ) async throws -> Overlay {
        let directory = TemporaryFolder.current.appending(path: "TimelineMomentTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "TimelineMomentTests-\(UUID().uuidString)")))
        let now = wallTime()
        for window in Set(frames.map(\.window)) {
            let times = frames.filter { $0.window == window }.map(\.secondsAgo)
            try await library.insert(frontWindow(
                id: window, bundleID: "com.example.app\(window)", appName: "App \(window)", windowTitle: "Window \(window)", url: nil,
                displayID: 1, startDate: now.addingTimeInterval(-times.max()!), endDate: now.addingTimeInterval(-times.min()! + (endsAtLastFrame ? 0 : 1))
            ))
        }
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let windowAt = Dictionary(uniqueKeysWithValues: frames.map { (now.addingTimeInterval(-$0.secondsAgo), $0.window) })
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            FrontWindow(spanID: windowAt[date] ?? 1, frame: nil)
        }
        for frame in frames.sorted(by: { $0.secondsAgo > $1.secondsAgo }) {
            pipeline.submit(CaptureSample(
                pixelBuffer: frame.picture ?? TestImages.pixelBuffer(lines: ["\(Int(frame.secondsAgo)) seconds ago"]),
                displayID: 1, date: now.addingTimeInterval(-frame.secondsAgo), scale: 1
            ))
        }
        await pipeline.seal()
        await indexer.drain()

        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let controller = TimelineViewController(
            services: services, toasts: ToastPresenter(motion: .test, display: { nil }, orderIn: { _ in }), wallTime: wallTime
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 1080), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: width, height: 1080))
        controller.view.layoutSubtreeIfNeeded()
        return Overlay(
            controller: controller, window: window, library: library, pipeline: pipeline, services: services,
            preferences: preferences, recordedAt: now
        )
    }

    /// The next movement can arrive before a failed load disables Highlight Text.
    /// It must be usable once the next picture is shown, without a third movement.
    @Test(.timeLimit(.minutes(1))) func aQueuedPictureRestoresHighlightTextAfterALoadFailure() async throws {
        let overlay = try await makeOverlay(
            [Recorded(secondsAgo: 900), Recorded(secondsAgo: 100), Recorded(secondsAgo: 5)],
            wallTime: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        defer { overlay.close() }
        let missing = overlay.date(secondsAgo: 500)
        try await overlay.library.insert(ChunkRecord(id: 99, relativePath: "missing.mov", displayID: 1, width: 100, height: 100, startDate: missing))
        try await overlay.library.insert(FrameRecord(id: 99, date: missing, chunkID: 99, chunkIndex: 0, windowSpanID: 1))
        try await overlay.library.sealChunk(id: 99, frameCount: 1, byteCount: 1)
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 800)))
        let button = try #require(overlay.button("Highlight Text"))
        let view = overlay.frameView
        let strip = overlay.strip
        try #require(view.isTextPending && button.isEnabled)
        // The test clock holds the first reading. Clearing its picture reports
        // that it is no longer pending, while the failed request is still running.
        let report = view.onTextPendingChange
        defer { view.onTextPendingChange = report }
        let next = overlay.date(secondsAgo: 90)
        var queued = false
        view.onTextPendingChange = {
            report?()
            guard !queued, view.image == nil else { return }
            queued = true
            strip.skip(to: strip.layout.offset(for: next))
        }
        strip.skip(to: strip.layout.offset(for: missing))
        #expect(!queued)
        #expect(view.image != nil)
        await overlay.controller.settle()
        #expect(queued)
        #expect(overlay.controller.shownPicture?.frame.date == overlay.date(secondsAgo: 100))
        #expect(view.isTextPending)
        #expect(button.isEnabled)
    }

    /// The time button's title for a moment, at the default zoom, where it names the second.
    private func title(of date: Date) -> String { MomentFormatter(now: Date()).string(for: date, toTheSecond: true) }

    /// A window came to the front after the last picture and none was taken of it. Its result
    /// opens at its time and says so: the picture before it, also one of the instant the window
    /// came, is of another window.
    @Test(.timeLimit(.minutes(1)), arguments: [1195.0, 1200]) func aResultWithNoPictureOpensWithoutThePictureBeforeIt(secondsAgo: TimeInterval) async throws {
        let overlay = try await makeOverlay(
            [Recorded(secondsAgo: 1200), Recorded(secondsAgo: 1000, window: 2)], wallTime: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        defer { overlay.close() }
        let time = overlay.date(secondsAgo: secondsAgo)
        try await overlay.library.insert(frontWindow(
            id: 50, bundleID: "com.example.mail", appName: "Mail", windowTitle: "Hawfinch", url: nil, displayID: 1, startDate: time, endDate: time + 15
        ))
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 1000)))
        let result = try #require(try await overlay.library.search(SearchQuery(text: "hawfinch")).first)
        #expect(result.frame == nil && result.date == time)
        controller.show(result)
        await controller.settle()
        #expect(overlay.strip.layout.clockDate(at: overlay.strip.playheadOffset) == time)
        #expect(controller.shownPicture == nil)
        #expect(overlay.views.contains { ($0 as? NSTextField)?.stringValue == "Picture Not Available" && !$0.isHiddenOrHasHiddenAncestor })
    }

    /// Screen jumps cross recordings of other kinds only on request. A
    /// picture right beside the live edge can be chosen just as precisely.
    @Test(.timeLimit(.minutes(1))) func screenJumpsReachTheNearestPicturesAcrossSoundAndMarkers() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 1200), Recorded(secondsAgo: 950.25), Recorded(secondsAgo: 0.125, window: 2)
        ], wallTime: { now })
        defer { overlay.close() }
        let time = now - 500
        let sound = try await overlay.library.beginSound(.microphone, at: time - 10)
        try await overlay.library.endSound(id: sound.id, at: time + 10, byteCount: 120)
        try await overlay.library.addMarker(at: time)
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .moment(time))
        let strip = overlay.strip
        let scale = overlay.zoomControl.value
        for (label, date) in [("Previous Screen Recording", now - 950.25), ("Next Screen Recording", now - 0.125)] {
            controller.show(time)
            await controller.settle()
            controller.view.layoutSubtreeIfNeeded()
            #expect(strip.layout.clockDate(at: strip.playheadOffset) == time)
            #expect(controller.shownPicture == nil)
            let button = try #require(overlay.button(label))
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: controller.view)
            #expect(controller.view.hitTest(point) === button)
            button.performClick(nil)
            await controller.settle()
            #expect(controller.shownPicture?.frame.date == date)
            #expect(strip.layout.clockDate(at: strip.playheadOffset) == date)
            #expect(overlay.zoomControl.value == scale)
            #expect(button.isHiddenOrHasHiddenAncestor)
        }
        controller.show(time)
        await controller.settle()
        let button = try #require(overlay.button("Next Screen Recording"))
        button.performClick(nil)
        controller.show(time + 5)
        await controller.settle()
        #expect(strip.layout.clockDate(at: strip.playheadOffset) == time + 5)
        #expect(controller.shownPicture == nil)
    }

    /// A break has its blurred pictures and its buttons from the moment the playhead enters
    /// it: they were read while the playhead was beside it.
    @Test(.timeLimit(.minutes(1))) func aBreakBesideThePlayheadIsShownWithItsPicturesAtOnce() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 1200), Recorded(secondsAgo: 1150), Recorded(secondsAgo: 100, window: 2)])
        defer { overlay.close() }
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 100)))
        #expect(controller.shownPicture != nil)
        await controller.pausePicturesRead()
        let strip = overlay.strip
        strip.skip(to: strip.layout.offset(for: overlay.date(secondsAgo: 600)))
        #expect(controller.shownPicture == nil)
        let cover = try #require(overlay.views.compactMap { $0 as? PauseView }.first { $0.alphaValue == 1 })
        let pictures = try #require(cover.subviews.first?.layer?.sublayers?.filter { $0.delegate == nil })
        #expect(pictures.count == 3)
        #expect(pictures[0].contents != nil && pictures[1].contents != nil)
        for label in ["Previous Screen Recording", "Next Screen Recording"] {
            #expect(overlay.button(label)?.isHiddenOrHasHiddenAncestor == false)
        }
    }

    /// A move from one recording into another, across the break between them, leaves no
    /// black: the picture it left stays, without being the playhead's, until the picture
    /// it came to is read.
    @Test(.timeLimit(.minutes(1))) func thePictureOfARecordingStaysUntilTheNextRecordingsIsRead() async throws {
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 1200), Recorded(secondsAgo: 1150), Recorded(secondsAgo: 100, window: 2), Recorded(secondsAgo: 50, window: 2),
        ])
        defer { overlay.close() }
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 1150)))
        let before = try #require(overlay.frameView.image)
        let strip = overlay.strip
        strip.skip(to: strip.layout.offset(for: overlay.date(secondsAgo: 60)))
        #expect(controller.shownPicture == nil)
        #expect(overlay.frameView.image === before)
        #expect(overlay.views.compactMap { $0 as? PauseView }.allSatisfy { $0.alphaValue == 0 })
        await controller.settle()
        #expect(controller.shownPicture?.frame.id == 3)
        #expect(overlay.frameView.image != nil && overlay.frameView.image !== before)
    }

    /// Past a break the cover stays, with its buttons, until the picture there is read.
    @Test(.timeLimit(.minutes(1))) func theCoverOfABreakStaysUntilThePicturePastItIsRead() async throws {
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 1200), Recorded(secondsAgo: 1150), Recorded(secondsAgo: 100, window: 2), Recorded(secondsAgo: 50, window: 2),
        ])
        defer { overlay.close() }
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 1150)))
        await controller.pausePicturesRead()
        let strip = overlay.strip
        strip.skip(to: strip.layout.offset(for: overlay.date(secondsAgo: 600)))
        let cover = try #require(overlay.views.compactMap { $0 as? PauseView }.first { $0.alphaValue == 1 })
        #expect(overlay.frameView.image == nil)
        strip.skip(to: strip.layout.offset(for: overlay.date(secondsAgo: 60)))
        #expect(cover.alphaValue == 1)
        #expect(overlay.button("Next Screen Recording")?.isHiddenOrHasHiddenAncestor == false)
        await controller.settle()
        #expect(cover.alphaValue == 0)
        #expect(controller.shownPicture?.frame.id == 3)
        #expect(overlay.button("Next Screen Recording")?.isHiddenOrHasHiddenAncestor != false)
    }

    @Test(.timeLimit(.minutes(1))) func screenJumpsEndAtTheFirstAndLastPictures() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 850)])
        defer { overlay.close() }
        let controller = overlay.controller
        let early = overlay.date(secondsAgo: 1400), late = overlay.date(secondsAgo: 400)
        try await overlay.library.addMarker(at: early)
        try await overlay.library.addMarker(at: late)
        await controller.prepare(on: nil, opening: .moment(early))
        let forward = try #require(overlay.button("Next Screen Recording"))
        #expect(!forward.isHiddenOrHasHiddenAncestor)
        #expect(overlay.button("Previous Screen Recording")?.isHiddenOrHasHiddenAncestor != false)
        controller.show(late)
        await controller.settle()
        let back = try #require(overlay.button("Previous Screen Recording"))
        #expect(!back.isHiddenOrHasHiddenAncestor)
        #expect(forward.isHiddenOrHasHiddenAncestor)
        back.performClick(nil)
        await controller.settle()
        let picture = try #require(controller.shownPicture?.frame)
        #expect(picture.id == 2)
        // Compare at the precision of the library's Unix timestamps.
        #expect(picture.date.timeIntervalSince1970 == overlay.date(secondsAgo: 850).timeIntervalSince1970)
    }

    /// A search result's moment is shown whole: the time button says the result's own time,
    /// not its frame's, and the outlines are drawn only once the frame they belong to is
    /// shown. At no step does the overlay say the new moment's time, or draw its outlines,
    /// over the picture of the moment before.
    @Test(.timeLimit(.minutes(1))) func aResultsMomentIsShownWholeWithItsPicture() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 600), Recorded(secondsAgo: 400), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 590)))
        let before = try #require(overlay.frameView.image)
        let beforeTitle = overlay.timeButton.title

        let frame = try #require(try await overlay.library.frame(at: overlay.date(secondsAgo: 399)))
        // A moment recorded 70 seconds after its frame, as a marker or an event is.
        let result = SearchResult(frame: frame, date: overlay.date(secondsAgo: 330), matches: [CGRect(x: 10, y: 10, width: 100, height: 20)])
        overlay.controller.show(result)
        var states: [(isNewPicture: Bool, title: String, highlights: [CGRect])] = []
        while overlay.frameView.image === before {
            states.append((false, overlay.timeButton.title, overlay.frameView.highlights))
            await Task.yield()
        }
        await overlay.controller.settle()
        for state in states {
            #expect(state.title == beforeTitle)
            #expect(state.highlights.isEmpty)
        }
        #expect(overlay.controller.currentFrame?.id == frame.id)
        #expect(overlay.timeButton.title == title(of: result.date))
        #expect(overlay.frameView.highlights == result.matches)
    }

    /// A recording removed while the timeline is open leaves no picture to
    /// copy and no earlier picture's details for Get Info to display.
    @Test(.timeLimit(.minutes(1))) func aMissingFrameClearsThePictureAndItsInfo() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 800)))
        let first = try #require(controller.shownPicture)
        #expect(try await controller.momentInfo(at: overlay.date(secondsAgo: 800)).frame?.reference.id == first.frame.id)
        try await overlay.library.deleteAll().requireComplete()
        let next = overlay.date(secondsAgo: 100)
        controller.show(next)
        await controller.settle()
        #expect(overlay.timeButton.title == title(of: next))
        #expect(controller.currentFrame == nil)
        #expect(overlay.frameView.image == nil)
        #expect(controller.shownPicture == nil)
        #expect(try await controller.momentInfo(at: next).frame == nil)
    }

    /// Two places asked for one after the other, the second further back than the loaded
    /// stretch while the first is being loaded: the overlay ends at the second.
    @Test(.timeLimit(.minutes(1))) func aLaterDestinationIsNeverOvertakenByAnEarlierOne() async throws {
        let day: TimeInterval = 86_400
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 40 * day, window: 1), Recorded(secondsAgo: 20 * day, window: 2), Recorded(secondsAgo: 5, window: 3),
        ])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        overlay.controller.show(overlay.date(secondsAgo: 20 * day - 1))
        overlay.controller.show(overlay.date(secondsAgo: 40 * day - 1))
        await overlay.controller.settle()
        let frame = try #require(overlay.controller.currentFrame)
        #expect(abs(frame.date.timeIntervalSince(overlay.date(secondsAgo: 40 * day))) < 1)
        #expect(overlay.timeButton.title == title(of: overlay.date(secondsAgo: 40 * day - 1)))
    }

    /// The first stretch holds the newest recording, even after a long time away.
    /// A step back from Now lands where the window was still in front.
    @Test(.timeLimit(.minutes(1))) func steppingBackAfterWeeksAwayReachesTheLastRecordedWindow() async throws {
        let age: TimeInterval = 40 * 86_400
        let overlay = try await makeOverlay([Recorded(secondsAgo: age + 900), Recorded(secondsAgo: age + 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        let strip = overlay.strip
        #expect(strip.layout.spans.map(\.appName) == ["App 1"])
        #expect(overlay.timeButton.title == "Now")
        strip.scroll(byPoints: -3 * strip.pointsPerSecond)
        await overlay.controller.settle()
        let date = strip.layout.date(at: strip.playheadOffset)
        let end = strip.layout.clockDate(at: strip.playheadOffset)
        #expect(abs(end.timeIntervalSince(overlay.date(secondsAgo: age + 4))) < 0.001)
        #expect(date == Library.lastMoment(before: end))
        #expect(try await overlay.library.moment(at: end).windows.isEmpty)
        #expect(overlay.controller.shownPicture?.frame.id == 2)
        let moment = try await overlay.library.moment(at: date)
        #expect(MomentDescription(moment).header.title == "Window 1")
    }

    /// A picture stamped exactly when a window closed is still its final picture.
    /// The previous one is many minutes older. Jumping forward uses the next start.
    @Test(.timeLimit(.minutes(1))) func aJumpAcrossAPauseKeepsThePictureAndStateAtEachEdge() async throws {
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 1800), Recorded(secondsAgo: 750),
            Recorded(secondsAgo: 120, window: 2), Recorded(secondsAgo: 5, window: 2),
        ], endsAtLastFrame: true)
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        let strip = overlay.strip
        let pause = try #require(strip.layout.gaps.first)
        strip.skip(to: pause.lowerBound)
        await overlay.controller.settle()
        let date = strip.layout.date(at: strip.playheadOffset)
        let frame = try #require(overlay.controller.shownPicture?.frame)
        #expect(frame.id == 2)
        #expect(date == Library.lastMoment(before: frame.date))
        let info = try await overlay.library.moment(at: date, showing: frame)
        #expect(info.frame?.reference.id == 2)
        #expect(MomentDescription(info).header.title == "Window 1")
        #expect(try await overlay.library.moment(at: frame.date).windows.isEmpty)
        await overlay.controller.refreshPresent(at: strip.layout.end + 1)
        #expect(strip.layout.clockDate(at: strip.playheadOffset) == frame.date)
        strip.skip(to: pause.upperBound)
        await overlay.controller.settle()
        let next = try #require(overlay.controller.shownPicture?.frame)
        #expect(next.id == 3)
        #expect(strip.layout.date(at: strip.playheadOffset) == next.date)
        let second = try await overlay.library.moment(at: next.date)
        #expect(MomentDescription(second).header.title == "Window 2")
    }

    /// A short interruption shows its reason instead of the previous picture.
    /// A frame stamped at the interruption still owns its exact instant.
    @Test(.timeLimit(.minutes(1))) func aShortInterruptionDoesNotClaimThePictureAtEitherEdge() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 700), Recorded(secondsAgo: 400.125),
            Recorded(secondsAgo: 390, window: 2), Recorded(secondsAgo: 5, window: 2),
        ], wallTime: { now }, endsAtLastFrame: true)
        defer { overlay.close() }
        let last = now - 400.125, next = now - 390
        let gap = try await overlay.library.insert(SpanRecord(
            kind: SpanRecord.unavailableKind, deviceID: 1, startDate: last, endDate: next, resolution: 0,
            identifier: ActivityRecorder.logIdentifier, value: StateReading.encoded(ActivityRecorder.NotRunningValue(application: .current)),
            source: "test"
        ))
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .moment(last))
        let label = try #require(overlay.views.compactMap { $0 as? PictureLabel }.first)
        #expect(overlay.strip.layout.screenGaps.isEmpty)
        #expect(controller.shownPicture?.frame.date == last)
        #expect(label.shown == nil)
        let final = try await controller.momentInfo(at: last)
        #expect(final.date == last)
        #expect(final.unavailableSources.isEmpty)
        #expect(MomentDescription(final).header.title == "Window 1")

        let inside = last + 0.125
        overlay.strip.skip(to: overlay.strip.layout.offset(for: inside))
        #expect(controller.currentFrame == nil)
        #expect(overlay.frameView.image == nil)
        #expect(controller.shownPicture == nil)
        await controller.settle()
        #expect(controller.shownPicture == nil)
        #expect(controller.currentFrame == nil)
        #expect(overlay.frameView.image == nil)
        let info = try await controller.momentInfo(at: inside)
        #expect(info.frame == nil)
        #expect(info.unavailableSources.map(\.id) == [gap])
        #expect(info.windows.isEmpty)
        #expect(label.shown?.text == "\(LocalizedText.appName) was not running")
        #expect(label.shown?.text == MomentDescription(info).headline?.text)

        controller.show(next)
        await controller.settle()
        #expect(controller.shownPicture?.frame.date == next)
        #expect(label.shown == nil)
        let resumed = try await controller.momentInfo(at: next)
        #expect(resumed.unavailableSources.isEmpty)
        #expect(MomentDescription(resumed).header.title == "Window 2")

        // Cross the break in a single jump, then change direction before the
        // old picture has time to decode. Until then the picture left stays, as no one's.
        let left = overlay.frameView.image
        overlay.strip.skip(to: overlay.strip.layout.offset(for: last))
        #expect(controller.currentFrame == nil)
        #expect(left != nil && overlay.frameView.image === left)
        overlay.strip.skip(to: overlay.strip.layout.offset(for: inside))
        await controller.settle()
        #expect(overlay.frameView.image == nil)
        #expect(controller.shownPicture == nil)

        try await overlay.library.insert(frontWindow(
            id: 10, bundleID: "com.example.new", appName: "New", windowTitle: "New window", url: nil,
            displayID: 1, startDate: last, endDate: next
        ))
        let changed = try await overlay.library.moment(at: last)
        #expect(changed.windows.map { $0.span.id } == [10])
    }

    /// The clock at the edge is halfway between ticks. Its marker belongs to the
    /// last recorded instant but colors the very tick the playhead raises there.
    @Test(.timeLimit(.minutes(1))) func aMarkerAtAHalfStepPauseEdgeColorsOnlyThePlayheadTick() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000.5)
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 1800), Recorded(secondsAgo: 750),
            Recorded(secondsAgo: 120, window: 2), Recorded(secondsAgo: 5, window: 2),
        ], wallTime: { now }, endsAtLastFrame: true)
        defer { overlay.close() }
        let controller = overlay.controller, strip = overlay.strip
        await controller.prepare(on: nil, opening: .present)
        let pause = try #require(strip.layout.gaps.first)
        let edge = now - 750
        strip.skip(to: pause.lowerBound)
        await controller.settle()
        controller.toggleMarker()
        while strip.markerOffsets.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let track = try #require(overlay.views.compactMap { $0 as? TimelineTrackView }.first)
        track.layoutContentIfNeeded()
        let raised = track.raisedTicks(at: CACurrentMediaTime()).filter(\.isPlayheadTick)
        #expect(raised.map(\.tick.date) == [edge + 0.5])
        #expect(track.markerTicks == [edge + 0.5])
        #expect((strip.accessibilityValue() as? String)?.contains("marker") == true)
        let stored = try await overlay.library.markerDates(from: edge - 1, to: edge + 1)
        #expect(stored == [Library.lastMoment(before: edge)])
        strip.skip(to: pause.lowerBound - 0.5)
        await controller.settle()
        #expect((strip.accessibilityValue() as? String)?.contains("marker") == false)
        controller.show(try #require(stored.first))
        await controller.settle()
        #expect(controller.shownPicture?.frame.id == 2)
        controller.toggleMarker()
        while !strip.markerOffsets.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect((strip.accessibilityValue() as? String)?.contains("marker") == false)
    }

    /// The nearest tick may still be beyond the visible scale. As the clock
    /// reaches it the marker and the playhead move onto that tick together.
    @Test(.timeLimit(.minutes(1))) func aMarkerAtNowUsesOnlyVisibleTicks() async throws {
        let second = Date(timeIntervalSince1970: 1_700_000_000)
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 1800), Recorded(secondsAgo: 5)
        ], system: .test(clock: TestClock()), wallTime: { second + 0.95 })
        defer { overlay.close() }
        let controller = overlay.controller
        try await overlay.library.addMarker(at: second + 0.75)
        await controller.prepare(on: nil, opening: .present)
        let track = try #require(overlay.views.compactMap { $0 as? TimelineTrackView }.first)
        track.layoutContentIfNeeded()
        func playhead() -> [Date] {
            track.raisedTicks(at: CACurrentMediaTime()).filter(\.isPlayheadTick).map(\.tick.date)
        }
        #expect(playhead() == [second])
        #expect(track.markerTicks == [second])
        await controller.refreshPresent(at: second + 1)
        #expect(playhead() == [second + 1])
        #expect(track.markerTicks == [second + 1])
    }

    /// The stretch loaded for a destination in a long pause reaches the previous
    /// recording, so the moment keeps its position in the pause.
    @Test(.timeLimit(.minutes(1))) func aDestinationInALongPauseHasBothEdgesInReach() async throws {
        let day: TimeInterval = 86_400
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 90 * day), Recorded(secondsAgo: 5, window: 2),
        ])
        defer { overlay.close() }
        let date = overlay.date(secondsAgo: 40 * day)
        await overlay.controller.prepare(on: nil, opening: .moment(date))
        let strip = overlay.strip
        #expect(strip.layout.spans.map(\.appName) == ["App 1", "App 2"])
        #expect(strip.layout.gap(containing: strip.playheadOffset) != nil)
        #expect(abs(strip.layout.date(at: strip.playheadOffset).timeIntervalSince(date)) < 0.001)
    }

    /// A marker in an otherwise empty library has a time and a caption even
    /// though there was never a picture to load.
    @Test(.timeLimit(.minutes(1))) func markersAloneHaveAPlaceOnTheTimeline() async throws {
        let overlay = try await makeOverlay([], wallTime: { Date(timeIntervalSince1970: 1_700_000_000) })
        defer { overlay.close() }
        let start = overlay.date(secondsAgo: 900)
        let point = start + 450.125
        try await overlay.library.addMarker(at: start)
        try await overlay.library.addMarker(at: point)
        let controller = overlay.controller, strip = overlay.strip
        await controller.prepare(on: nil, opening: .moment(start))
        #expect(strip.layout.start == start)
        #expect(strip.layout.gaps.count == 2)
        #expect(controller.shownPicture == nil)
        #expect(overlay.views.compactMap { $0 as? PauseView }.filter { $0.alphaValue > 0 }.count == 1)
        let caption = try #require(overlay.views.compactMap { $0 as? PauseView }.first { $0.alphaValue > 0 })
        #expect(caption.alphaValue == 1)
        #expect(caption.descendants(ofType: NSTextField.self).contains { $0.stringValue == PauseView.noScreenRecordingTitle })
        strip.skip(to: strip.layout.nearestRecordedOffset(to: 400))
        await controller.settle()
        #expect(strip.layout.date(at: strip.playheadOffset) == point)
        #expect((strip.accessibilityValue() as? String)?.hasSuffix(", marker, No Screen Recording") == true)
        await controller.refreshPresent(at: strip.layout.end + 10)
        #expect(strip.layout.date(at: strip.playheadOffset) == point)
        #expect(try await controller.momentInfo(at: point).frame == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aRecentEventCanBeSelectedJustBeforeNow() async throws {
        let overlay = try await makeOverlay([], wallTime: { Date(timeIntervalSince1970: 1_700_000_000) })
        defer { overlay.close() }
        let date = overlay.date(secondsAgo: 0.125)
        try await overlay.library.addMarker(at: date)
        await overlay.controller.prepare(on: nil, opening: .moment(date))
        #expect(overlay.timeButton.title != "Now")
        #expect(overlay.button("Get Info")?.isEnabled == true)
        await overlay.controller.refreshPresent(at: overlay.recordedAt + 1)
        #expect(overlay.strip.layout.date(at: overlay.strip.playheadOffset) == date)
        overlay.strip.skip(to: overlay.strip.layout.duration)
        #expect(overlay.timeButton.title == "Now")
    }

    /// An audio clip in a long screen pause interrupts the jump in both directions.
    /// Get Info must not inherit the window at the edge of the pause.
    @Test(.timeLimit(.minutes(1))) func audioInsideAScreenPauseCanBeSelected() async throws {
        let overlay = try await makeOverlay(
            [Recorded(secondsAgo: 1400), Recorded(secondsAgo: 5, window: 2)],
            wallTime: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        defer { overlay.close() }
        let start = overlay.date(secondsAgo: 850), end = start + 120
        let sound = try await overlay.library.beginSound(.microphone, at: start)
        try await overlay.library.endSound(id: sound.id, at: end, byteCount: 120)
        let controller = overlay.controller, strip = overlay.strip
        let time = start + 37
        await controller.prepare(on: nil, opening: .moment(time))
        #expect(strip.layout.gaps.count == 2)
        #expect(strip.layout.gap(containing: strip.playheadOffset) == nil)
        #expect(strip.layout.screenGap(containing: strip.playheadOffset) != nil)
        #expect(strip.layout.date(at: strip.playheadOffset) == time)
        #expect((strip.accessibilityValue() as? String)?.hasSuffix(", No Screen Recording") == true)
        #expect(controller.shownPicture == nil)
        #expect(try await controller.momentInfo(at: time).frame == nil)
        controller.show(end + 250)
        await controller.settle()
        #expect((strip.accessibilityValue() as? String)?.hasSuffix(", No Screen Recording") == true)
        strip.settleOutOfPause()
        await controller.settle()
        #expect(strip.layout.date(at: strip.playheadOffset) == Library.lastMoment(before: end))
        #expect((strip.accessibilityValue() as? String)?.hasSuffix(", No Screen Recording") == true)
    }

    /// A pause clears the previous frame before any asynchronous work can finish.
    @Test(.timeLimit(.minutes(1))) func aPauseHasNoPictureToCopy() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 1000, window: 1), Recorded(secondsAgo: 200, window: 2), Recorded(secondsAgo: 5, window: 2)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 199)))
        #expect(overlay.controller.shownPicture?.frame.id == overlay.controller.currentFrame?.id)
        // The middle of the pause, 1000 to 200 seconds ago (scrolling would jump across it).
        overlay.controller.show(overlay.date(secondsAgo: 600))
        await overlay.controller.settle()
        #expect(overlay.frameView.image == nil)
        #expect(overlay.controller.currentFrame == nil)
        #expect(overlay.controller.shownPicture == nil)
    }

    @Test(.timeLimit(.minutes(1))) func leavingAGapForNowHidesBothThePictureAndItsReflection() async throws {
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: 1000), Recorded(secondsAgo: 200, window: 2), Recorded(secondsAgo: 5, window: 2),
        ])
        defer { overlay.close() }
        overlay.preferences.isCinemaModeEnabled = true
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 600)))
        let covers = overlay.views.compactMap { $0 as? PauseView }
        let pause = try #require(covers.first { $0.alphaValue == 1 })
        let room = try #require(pause.layer?.sublayers?.first)
        let floor = try #require(room.sublayers?.first { $0.transform.m22 == -1 && $0.transform.m24 == 0 })
        let strip = try #require(floor.sublayers?.first)
        let blurred = try #require(pause.subviews.first?.layer?.sublayers?.first?.contents)
        #expect(!room.isHidden)
        #expect((strip.contents as AnyObject?) === (blurred as AnyObject))
        #expect((strip.contents as AnyObject?) !== overlay.frameView.image)
        #expect(controller.shownPicture == nil)
        controller.willClose(animated: false)
        await controller.prepare(on: nil, opening: .present)
        #expect(overlay.frameView.alphaValue == 0)
        #expect(covers.allSatisfy { $0.alphaValue == 0 })
    }

    /// At "Now" in Cinema Mode the overlay shows the desktop of the display it opens on, live.
    @Test(.timeLimit(.minutes(1))) func atNowInCinemaModeTheDisplayItOpensOnIsShownLive() async throws {
        var system = SystemSources.test()
        system.screen.displays = { _ in
            [CaptureDisplay(
                id: 1, scale: 1, menuBarHeight: 0,
                takeImage: { try ScreenImage(TestImages.screenImage(width: 1920, height: 1080)) },
                takeLiveImage: { try ScreenImage(TestImages.screenImage(width: 1920, height: 1080)) }
            )]
        }
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)], system: system)
        defer { overlay.close() }
        overlay.preferences.isCinemaModeEnabled = true
        await overlay.services.capture.restart(after: .zero).value
        try #require(overlay.services.capture.state == .capturing)
        await overlay.controller.prepare(on: 1, opening: .present)
        #expect(overlay.frameView.liveImage != nil)
        overlay.controller.didOpen(isVisible: false)
        #expect(overlay.frameView.liveImage != nil)
        #expect(overlay.frameView.alphaValue == 1)
        await overlay.services.capture.endCapture()
    }

    @Test(.timeLimit(.minutes(1))) func nowFollowsTheClockAndTheNewRecordingCanBeReachedByScrolling() async throws {
        var system = SystemSources.test()
        system.screen.displays = { _ in
            [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage(width: 1920, height: 1080)) }]
        }
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)], system: system)
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        let later = Date()
        try await overlay.library.insert(frontWindow(
            id: 2, bundleID: "com.example.later", appName: "Later", windowTitle: nil, url: nil,
            displayID: 1, startDate: later, endDate: nil
        ))
        overlay.services.activity.start()
        await overlay.services.activity.settle()
        await overlay.services.capture.restart(after: .zero).value
        let now = Date() + 7
        await overlay.controller.refreshPresent(at: now)
        // The clock does not split the movie. Looking back makes the new frame readable.
        #expect(try await overlay.library.frame(id: 3) == nil)
        let strip = overlay.strip
        #expect(strip.layout.date(at: strip.layout.duration) == now)
        #expect(strip.layout.spans.last?.appName == "Later")
        #expect(abs(strip.playheadOffset - strip.layout.duration) < 0.1)
        #expect(overlay.timeButton.title == "Now")
        strip.scroll(byPoints: -3 * strip.pointsPerSecond)
        await overlay.controller.settle()
        #expect(overlay.controller.shownPicture?.frame.id == 3)
        await overlay.services.capture.endCapture()
        await overlay.services.activity.shutDown()
    }

    @Test(.timeLimit(.minutes(1))) func aPastMomentStaysUnderThePlayheadAsTheEndAdvances() async throws {
        // A fixed time: on a busy Mac more than the 10 s below can pass before the overlay is prepared,
        // and the end never moves back.
        let opened = Date()
        let overlay = try await makeOverlay(
            [Recorded(secondsAgo: 900), Recorded(secondsAgo: 20), Recorded(secondsAgo: 5)], wallTime: { opened }
        )
        defer { overlay.close() }
        let chosen = overlay.date(secondsAgo: 15)
        await overlay.controller.prepare(on: nil, opening: .moment(chosen))
        let strip = overlay.strip
        let zoom = strip.pointsPerSecond
        let frame = try #require(overlay.controller.shownPicture?.frame)
        let now = overlay.recordedAt + 10
        await overlay.controller.refreshPresent(at: now)
        #expect(strip.layout.spans.last?.end == now)
        #expect(overlay.timeButton.title == MomentFormatter(now: now).string(for: chosen, toTheSecond: true))
        let later = now + TimelineLayout.gapThreshold
        await overlay.controller.refreshPresent(at: later)
        #expect(strip.layout.gaps.last?.upperBound == strip.layout.duration)
        #expect(abs(strip.layout.date(at: strip.playheadOffset).timeIntervalSince(chosen)) < 0.1)
        #expect(strip.pointsPerSecond == zoom)
        #expect(overlay.controller.shownPicture?.frame.id == frame.id)
    }

    @Test(.timeLimit(.minutes(1))) func aPauseCanBeginGrowAndEndWhileTheTimelineIsOpen() async throws {
        // A fixed time, so that a busy Mac cannot open the overlay after the ends set below.
        let opened = Date()
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)], wallTime: { opened })
        defer { overlay.close() }
        try await overlay.library.insert(frontWindow(
            id: 2, bundleID: "com.example.later", appName: "Later", windowTitle: nil, url: nil,
            displayID: 1, startDate: overlay.recordedAt, endDate: nil
        ))
        await overlay.controller.prepare(on: nil, opening: .present)
        let start = Date(timeIntervalSince1970: overlay.recordedAt.timeIntervalSince1970.rounded() + 5)
        let device = try await overlay.library.deviceID(identifier: "test-device", model: "Test")
        // A pause ends every state the log holds open, the window in front among them, and
        // resuming begins them again. A window on record through the pause would fill it.
        try await overlay.library.endSpan(id: 2, at: start, resolution: 0)
        let pause = try await overlay.library.insert(SpanRecord(
            kind: SpanRecord.unavailableKind, deviceID: device, startDate: start, endDate: nil, resolution: 0,
            identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"paused"}"#, source: "test"
        ))
        let strip = overlay.strip
        await overlay.controller.refreshPresent(at: start + 30)
        #expect(strip.layout.unrecorded(at: start + 15, pictureAt: nil).map(\.id) == [pause])
        await overlay.controller.refreshPresent(at: start + TimelineLayout.gapThreshold)
        #expect(strip.layout.gaps.last == strip.layout.offset(for: start)...strip.layout.duration)
        let end = start + 420
        await overlay.controller.refreshPresent(at: end)
        #expect(strip.layout.gaps.last?.upperBound == strip.layout.offset(for: end))
        try await overlay.library.endSpan(id: pause, at: end, resolution: 0)
        try await overlay.library.insert(frontWindow(
            id: pause + 1, bundleID: "com.example.later", appName: "Later", windowTitle: nil, url: nil,
            displayID: 1, startDate: end, endDate: nil
        ))
        await overlay.controller.refreshPresent(at: end + 10)
        #expect(strip.layout.spans.last?.start == end)
        #expect(strip.layout.spans.last?.end == end + 10)
    }

    @Test(.timeLimit(.minutes(1))) func aRefreshLeavesTheScrollViewsMomentumAlone() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        let strip = overlay.strip
        let end = strip.layout.end
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: strip.scrollView)
        strip.scroll(byPoints: -12 * strip.pointsPerSecond)
        await overlay.controller.refreshPresent(at: end + 5)
        #expect(strip.layout.end == end)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: strip.scrollView)
        await overlay.controller.refreshPresent(at: end + 6)
        #expect(strip.layout.end == end + 6)
        #expect(abs(strip.layout.date(at: strip.playheadOffset).timeIntervalSince(end) + 12) < 0.1)
    }

    @Test(.timeLimit(.minutes(1))) func theFirstRecordingAndItsMarkerAppearOnAnEmptyTimeline() async throws {
        let overlay = try await makeOverlay([])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        let strip = overlay.strip
        let start = strip.layout.end + 20
        await overlay.controller.refreshPresent(at: start)
        #expect(strip.layout.isEmpty && strip.markerOffsets.isEmpty)
        try await overlay.library.insert(frontWindow(
            id: 1, bundleID: "com.example.editor", appName: "Editor", windowTitle: nil, url: nil,
            displayID: 1, startDate: start + 1, endDate: nil
        ))
        try await overlay.library.addMarker(at: start + 2)
        await overlay.controller.refreshPresent(at: start + 10)
        #expect(strip.layout.spans.first?.appName == "Editor")
        #expect(abs(strip.layout.duration - 9) < 0.001)
        #expect(strip.markerOffsets == [1])
    }

    /// A late wake does not delay the next second. A jump to a time after a clock
    /// change and a tick then share one end, even when the wall clock goes back.
    @Test(.timeLimit(.minutes(1))) func aClockChangeDoesNotStopTheEndOrMoveTheNextDeadline() async throws {
        final class Wall { var date = Date() }
        let wall = Wall()
        let clock = TestClock()
        let overlay = try await makeOverlay(
            [Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)], system: .test(clock: clock), wallTime: { wall.date }
        )
        defer { overlay.close() }
        let controller = overlay.controller
        let strip = overlay.strip
        await controller.prepare(on: nil, opening: .present)
        controller.didOpen(isVisible: true)
        await clock.advance(by: .milliseconds(1750))
        while strip.layout.end < wall.date + 1.75 { try await Task.sleep(for: .milliseconds(10)) }
        wall.date += 3600
        let forward = wall.date
        controller.show(forward)
        await controller.settle()
        #expect(strip.layout.end == forward)
        wall.date -= 7200
        // The clock is at 1.75 s. Wake at 2 s, even with a late previous refresh.
        let wake = Task { try await clock.sleep(for: .milliseconds(250)) }
        await clock.advance(by: .milliseconds(250))
        wake.cancel()
        while strip.layout.end < forward + 0.25 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(strip.layout.end == forward + 0.25)
        #expect(overlay.timeButton.title == "Now")
        await controller.refreshPresent(at: wall.date)
        #expect(strip.layout.end == forward + 0.25)
    }

    /// A marker at Now can move the end while a destination loads an older stretch.
    /// Both changes must survive, regardless of which read finishes first.
    @Test(.timeLimit(.minutes(1))) func aMarkerAndAnEarlierDestinationKeepBothEnds() async throws {
        final class Wall { var date = Date() }
        let wall = Wall()
        let age: TimeInterval = 40 * 86_400
        let overlay = try await makeOverlay([
            Recorded(secondsAgo: age + 10), Recorded(secondsAgo: age), Recorded(secondsAgo: 5, window: 2)
        ], wallTime: { wall.date })
        defer { overlay.close() }
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .present)
        controller.didOpen(isVisible: false)
        let destination = overlay.date(secondsAgo: age + 5)
        wall.date += 30
        controller.toggleMarker()
        controller.show(destination)
        await controller.settle()
        let strip = overlay.strip
        while strip.layout.end < wall.date { try await Task.sleep(for: .milliseconds(10)) }
        #expect(abs(strip.layout.date(at: strip.playheadOffset).timeIntervalSince(destination)) < 0.001)
        #expect(controller.shownPicture?.frame.id == 1)
    }

    /// The content is translated at Now. The same bar grows, and at a coarse zoom
    /// several changes together have to make a pixel before the drawing moves.
    @Test(.timeLimit(.minutes(1))) func theClockExtendsTheBarWithoutLayingOutTheStripAgain() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        let strip = overlay.strip
        let track = try #require(overlay.views.compactMap { $0 as? TimelineTrackView }.first)
        let content = try #require(track.subviews.first)
        let glass = try #require(content.subviews.compactMap { $0 as? TimelineBarGlass }.first)
        let end = strip.layout.end
        track.layoutContentIfNeeded()
        let initialWidth = try #require(glass.bars.last?.width)
        await overlay.controller.refreshPresent(at: end + 1)
        track.layoutContentIfNeeded()
        let width = try #require(glass.bars.last?.width)
        #expect(abs(width - initialWidth - strip.pointsPerSecond) < 0.001)
        #expect(abs((content.layer?.sublayerTransform.m41 ?? .nan) + strip.pointsPerSecond) < 0.001)

        strip.pointsPerSecond = 0.047
        track.layoutContentIfNeeded()
        let before = glass.bars
        await overlay.controller.refreshPresent(at: end + 2)
        track.layoutContentIfNeeded()
        #expect(glass.bars == before)
        #expect(content.layer?.sublayerTransform.m41 == 0)
        await overlay.controller.refreshPresent(at: end + 31)
        track.layoutContentIfNeeded()
        #expect(glass.bars != before)
        #expect(abs(strip.playheadOffset - strip.layout.duration) < 0.001)
        #expect(abs((content.layer?.sublayerTransform.m41 ?? .nan) + 30 * strip.pointsPerSecond) < 0.001)
    }

    /// Growing beyond the laid-out stretch changes nothing in it. Scrolling back
    /// to the end must then draw the new part of the recording.
    @Test(.timeLimit(.minutes(1))) func scrollingToAnEndThatGrewOffScreenShowsTheWholeBar() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 3600), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 1800)))
        let strip = overlay.strip
        let track = try #require(overlay.views.compactMap { $0 as? TimelineTrackView }.first)
        let content = try #require(track.subviews.first)
        let glass = try #require(content.subviews.compactMap { $0 as? TimelineBarGlass }.first)
        track.layoutContentIfNeeded()
        let before = glass.bars
        let end = strip.layout.end + 90
        await overlay.controller.refreshPresent(at: end)
        track.layoutContentIfNeeded()
        #expect(glass.bars == before)
        strip.playheadOffset = strip.layout.duration
        track.layoutContentIfNeeded()
        let bar = try #require(glass.bars.last)
        #expect(abs(bar.minX + bar.width + content.frame.minX + 1 - strip.bounds.midX) < 0.001)
        #expect(strip.layout.spans.last?.end == end)
    }

    /// Time can pass between taking the time for a read and scheduling the
    /// next wake. The end must catch up without waiting for another second.
    @Test(.timeLimit(.minutes(1))) func aDelayedReadDoesNotLoseTheLastTick() async throws {
        let clock = TestClock()
        let start = Date()
        var delayNextRead = false
        let overlay = try await makeOverlay([Recorded(secondsAgo: 30)], system: .test(clock: clock), wallTime: {
            if delayNextRead {
                delayNextRead = false
                clock.advance(to: clock.now.advanced(by: .seconds(12)))
                return start + 0.1
            }
            return start
        })
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        delayNextRead = true
        overlay.controller.didOpen(isVisible: true)
        while overlay.strip.layout.end < start + 12 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(overlay.strip.layout.end == start + 0.1 + 12)
    }

    @Test(.timeLimit(.minutes(1))) func theClockRunsOnlyWhileTheOpenOverlayCanBeSeen() async throws {
        let clock = TestClock()
        let system = SystemSources.test(clock: clock)
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)], system: system)
        defer { overlay.close() }
        let controller = overlay.controller
        await controller.prepare(on: nil, opening: .present)
        #expect(!controller.isFollowingPresent)
        let start = overlay.strip.layout.end
        controller.didOpen(isVisible: true)
        await clock.advance(by: .seconds(12))
        while overlay.strip.layout.end < start + 12 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(overlay.timeButton.title == "Now")
        controller.visibilityChanged(false)
        #expect(!controller.isFollowingPresent)
        controller.visibilityChanged(true)
        #expect(controller.isFollowingPresent)
        controller.willClose(animated: true)
        system.announcements.workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        controller.visibilityChanged(true)
        #expect(!controller.isFollowingPresent)
    }

    @Test(.timeLimit(.minutes(1))) func cancelingAnOptionScrollLetsTheClockRunAgain() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 900), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 45)))
        func zoom(_ phase: CGScrollPhase) throws {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0))
            event.flags = [.maskAlternate]
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            let wheel = try #require(NSEvent(cgEvent: event))
            #expect(overlay.controller.handleGesture(wheel))
        }
        let end = overlay.strip.layout.end
        try zoom(.began)
        await overlay.controller.refreshPresent(at: end + 1)
        #expect(overlay.strip.layout.end == end)
        try zoom(.cancelled)
        await overlay.controller.refreshPresent(at: end + 2)
        #expect(overlay.strip.layout.end == end + 2)
    }

    /// Return to Now goes to the present as it is, not as it was when the overlay opened:
    /// what was recorded since can be reached.
    @Test(.timeLimit(.minutes(1))) func returnToNowReachesWhatWasRecordedSinceTheOverlayOpened() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 600), Recorded(secondsAgo: 400), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 500)))
        let later = Date()
        overlay.pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Later"]), displayID: 1, date: later, scale: 1))
        await overlay.pipeline.seal()
        try #require(overlay.button("Return to Now")).performClick(nil)
        await overlay.controller.settle()
        #expect(overlay.timeButton.title == "Now")
        let layout = overlay.strip.layout
        #expect(layout.date(at: layout.duration) > later)
    }

    /// Put away with only the Marked filter on, the search says so on its button: a search
    /// is still in force.
    @Test(.timeLimit(.minutes(1))) func theSearchButtonSaysTheSearchWithoutWords() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 600), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .present)
        let marked = try #require(overlay.views.compactMap { $0 as? NSButton }.first { $0.title == "Marked" })
        marked.performClick(nil)
        overlay.controller.show(overlay.date(secondsAgo: 590))
        #expect(overlay.searchButton.accessibilityTitle() == "Marked")
    }

    /// To VoiceOver the timeline is one slider whose value is the moment shown with its app,
    /// a marker there, or the pause it is in; and the zoom slider's value is the stretch of
    /// time the timeline shows across the screen.
    @Test(.timeLimit(.minutes(1))) func voiceOverHearsTheMomentAndTheStretchShown() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 1000, window: 1), Recorded(secondsAgo: 200, window: 2), Recorded(secondsAgo: 5, window: 2)])
        defer { overlay.close() }
        try await overlay.library.addMarker(at: overlay.date(secondsAgo: 100))
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 150)))
        let strip = overlay.strip
        #expect(strip.isAccessibilityElement())
        #expect(strip.accessibilityRole() == .slider)
        let app = AppCatalog.shared.name(for: "com.example.app2")
        #expect(strip.accessibilityValue() as? String == "\(title(of: overlay.date(secondsAgo: 150))), \(app)")

        overlay.controller.show(overlay.date(secondsAgo: 100))
        await overlay.controller.settle()
        #expect(strip.accessibilityValue() as? String == "\(title(of: overlay.date(secondsAgo: 100))), marker, \(app)")

        // The middle of the pause (scrolling would jump across it).
        overlay.controller.show(overlay.date(secondsAgo: 600))
        await overlay.controller.settle()
        #expect((strip.accessibilityValue() as? String)?.hasSuffix(", No Screen Recording") == true)

        // 1920 points at 8 points a second.
        let slider = try #require(overlay.views.compactMap { $0 as? NSSlider }.first)
        #expect(slider.accessibilityValueDescription() == Duration.seconds(240).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .wide, maximumUnitCount: 2)))
    }

    /// On a narrow screen, with a long search on the search button and the zoom platter open,
    /// the three groups of the row do not overlap, and the time stays in the middle.
    @Test(.timeLimit(.minutes(1))) func theRowsGroupsKeepApartOnANarrowScreen() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 600), Recorded(secondsAgo: 5)], width: 1024)
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 590)))
        overlay.searchButton.title = String(repeating: "A long search that does not fit ", count: 8)
        overlay.zoomControl.setExpanded(true, animated: false)
        overlay.controller.view.layoutSubtreeIfNeeded()
        func frame(_ view: NSView) -> CGRect { view.convert(view.bounds, to: overlay.controller.view) }
        let play = try #require(overlay.button("Play")), now = try #require(overlay.button("Return to Now"))
        #expect(frame(overlay.searchButton).maxX <= frame(play).minX)
        #expect(frame(now).maxX <= frame(overlay.zoomControl).minX)
        #expect(abs(frame(overlay.timeButton).midX - 512) <= 0.5)
    }

    /// Every button of the overlay that shows only a symbol has a help tag.
    @Test(.timeLimit(.minutes(1))) func everySymbolButtonHasAHelpTag() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 600), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        await overlay.controller.prepare(on: nil, opening: .moment(overlay.date(secondsAgo: 590)))
        // Buttons with a title of their own, such as the search panel's, need no help tag.
        let buttons = overlay.views.compactMap { $0 as? NSButton }
        for label in ["Play", "Return to Now", "Zoom", "Highlight Text", "Get Info", "More"] {
            let button = buttons.first { $0.title.isEmpty && $0.accessibilityLabel() == label }
            #expect(button?.toolTip?.isEmpty == false, "\(label)")
        }
        let collapse = buttons.first { $0.action == NSSelectorFromString("collapseButtonPressed") }
        #expect(collapse?.toolTip == "Collapse")
        for button in overlay.glassButtons where button.title.isEmpty {
            #expect(button.toolTip?.isEmpty == false, "\(button.accessibilityLabel() ?? "")")
        }
    }

    /// At "Now" the live desktop shows whatever is recorded; while recording is paused a
    /// notice says so with the action that resumes it, and nowhere else is it shown.
    @Test(.timeLimit(.minutes(1))) func atNowAPauseOfRecordingIsSaidWithTheWayToResume() async throws {
        let overlay = try await makeOverlay([Recorded(secondsAgo: 600), Recorded(secondsAgo: 5)])
        defer { overlay.close() }
        overlay.preferences.isRecordingEnabled = false
        await overlay.controller.prepare(on: nil, opening: .present)
        let notice = try #require(overlay.views.compactMap { $0 as? RecordingNotice }.first)
        #expect(!notice.isHidden && notice.reason == .paused)
        let resume = try #require(notice.subviewsDeep.compactMap { $0 as? NSButton }.first)
        #expect(resume.title == "Resume Recording")
        // Away from "Now" the notice gives way to what the moment shows.
        overlay.controller.show(overlay.date(secondsAgo: 590))
        await overlay.controller.settle()
        #expect(notice.isHidden)
        try #require(overlay.button("Return to Now")).performClick(nil)
        await overlay.controller.settle()
        #expect(!notice.isHidden)
        resume.performClick(nil)
        #expect(overlay.preferences.isRecordingEnabled)
    }

    /// One reason at a time, in the order capture meets them: the switch before the
    /// permission, which capture asks for only while recording is on.
    @Test func theNoticeSaysTheFirstThingInTheWay() {
        #expect(RecordingNotice.Reason(isRecordingEnabled: false, state: .needsPermission) == .paused)
        #expect(RecordingNotice.Reason(isRecordingEnabled: false, state: .paused) == .paused)
        #expect(RecordingNotice.Reason(isRecordingEnabled: true, state: .needsPermission) == .notAllowed)
        #expect(RecordingNotice.Reason(isRecordingEnabled: true, state: .capturing) == nil)
        #expect(RecordingNotice.Reason(isRecordingEnabled: true, state: .displaysAsleep) == nil)
    }
}

private extension NSView {
    var subviewsDeep: [NSView] { subviews.flatMap { [$0] + $0.subviewsDeep } }
}
