import Foundation
import Synchronization
import Testing
@testable import App

@Suite(.temporaryFolder) struct CapturePipelineTests {
    enum Loss: CaseIterable, Sendable { case queueFull, invalidatedWindow, writeFailure }

    /// A newly taken black image must reach the library even if it looks exactly like
    /// the one that failed. A third unchanged image should be suppressed as usual.
    @Test(.timeLimit(.minutes(1)), arguments: Loss.allCases)
    func aStillDisplayRecoversFromALostSample(_ loss: Loss) async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Recovery")))
        let clock = TestClock()
        let indexer = TextIndexer(library: library, clock: clock, reader: TestReader())
        let work = OrderedTasks(priority: .utility)
        let invalid = Mutex(loss == .invalidatedWindow)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: clock, work: work) { _, _ in
            let result: FrontWindow.Observation = invalid.withLock { $0 } ? .invalidated : .observed(nil)
            return Task { result }
        }
        let held = TestSuspension()
        defer { held.release() }
        let database = try SQLiteDatabase.beside(library)
        switch loss {
        case .queueFull:
            // Fill exactly the four waiting slots. The writer cannot take one
            // until released, even if the rest of the test is preempted.
            work.add { await held.suspendOnce() }
            let image = TestImages.pixelBuffer(lines: ["Waiting"], width: 400, height: 300)
            for _ in 0..<4 {
                pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: Date()))
            }
        case .invalidatedWindow:
            break
        case .writeFailure:
            try database.execute("CREATE TRIGGER refuse BEFORE INSERT ON chunk BEGIN SELECT RAISE(ABORT, 'refused'); END")
        }

        let attempts = Mutex<[CaptureSample.Outcome]>([])
        let recorder = ScreenRecorder(clock: clock, displays: { _ in
            [CaptureDisplay(id: 2, scale: 2, menuBarHeight: 0) {
                try ScreenImage(TestImages.screenImage { context in
                    context.setFillColor(gray: 0, alpha: 1)
                    context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
                })
            }]
        }, onTurn: {}, sink: { sample in
            attempts.withLock { $0.append(sample.outcome) }
            pipeline.submit(sample)
        }, onInterruption: { _ in Issue.record("Unexpected interruption") })
        try await recorder.start(CaptureConfiguration(interval: 3600))
        held.release()
        await pipeline.seal()
        let prior: Int64 = loss == .queueFull ? 4 : 0
        #expect(try await library.identifierSeeds().frame == prior)
        #expect(attempts.withLock { $0.first?.didFail } == true)

        invalid.withLock { $0 = false }
        if loss == .writeFailure { try database.execute("DROP TRIGGER refuse") }
        for _ in 0..<2 {
            for task in await recorder.takeImages().values { await task.value }
            await pipeline.seal()
        }
        #expect(attempts.withLock { $0.map(\.didFail) } == [true, false])
        #expect(try await library.identifierSeeds().frame == prior + 1)
        #expect(try await library.frame(id: prior + 1)?.displayID == 2)
        await recorder.stop()
        await indexer.drain()
        try await library.close()
    }

    /// Delete All Recordings ends capture, and the app is quit before that is done. Both go on
    /// only when the image taken before is stored and its movie is finished.
    @Test(.timeLimit(.minutes(1))) @MainActor func everyoneWhoEndsCaptureWaitsForTheSameEnd() async throws {
        var system = SystemSources.test(clock: TestClock())
        system.screen.displays = { _ in
            [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage()) }]
        }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "CapturePipelineTests-\(UUID().uuidString)")))
        let permissions = await PermissionMonitor(system: system.permissions, workspace: system.announcements.workspace, clock: system.clock)
        let held = TestSuspension()
        defer { held.release() }
        let controller = CaptureController(
            library: library, seeds: try await library.identifierSeeds(), preferences: preferences, permissions: permissions,
            screen: system.screen, announcements: system.announcements, clock: system.clock, textReader: TestReader(),
            stateBox: CaptureStateBox(), counterparts: { _ in [] }, onStateChange: {},
            frontWindow: { _, _ in Task { await held.suspendOnce(); return .observed(nil) } }
        )
        // Capture that starts waits for its first image to be stored, which is held here.
        try await held.waitForArrival(during: controller.restart(after: .zero))
        controller.isSuspended = true
        let ended = Mutex(0)
        let ends = [0, 1].map { index in
            Task {
                if index == 0 { await controller.shutDown() } else { await controller.endCapture() }
                ended.withLock { $0 += 1 }
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(ended.withLock { $0 } == 0)
        held.release()
        for end in ends { await end.value }
        #expect(try await library.identifierSeeds().frame == 1)
        #expect(try library.unsealedChunks().isEmpty)
        #expect(controller.state == .paused)
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func anInsertedSampleCanStillLoseItsRowOrItsPicture() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Lost")), commitInterval: nil)
        let start = Date()
        try await library.insert(ChunkRecord(id: 1, relativePath: "test.mov", displayID: 1, width: 400, height: 300, startDate: start))
        let database = try SQLiteDatabase.beside(library)
        try database.execute("CREATE TRIGGER refuse BEFORE INSERT ON frame WHEN NEW.id = 4 BEGIN SELECT RAISE(ROLLBACK, 'refused'); END")
        func frame(_ index: Int) -> FrameRecord {
            FrameRecord(id: Int64(index + 1), date: start + Double(index), chunkID: 1, chunkIndex: index, windowSpanID: nil)
        }
        let saved = CaptureSample.Outcome()
        saved.inserted(in: try await library.insert(frame(0)))
        let lostTail = CaptureSample.Outcome()
        lostTail.inserted(in: try await library.insert(frame(1)))
        try await library.commit()
        let lostRow = CaptureSample.Outcome()
        lostRow.inserted(in: try await library.insert(frame(2)))
        #expect(!lostRow.didFail)
        await #expect(throws: SQLiteError.self) { try await library.insert(frame(3)) }
        #expect(lostRow.didFail)
        #expect(!lostTail.didFail)
        lostTail.fail()
        #expect(!saved.didFail)
        #expect(lostTail.didFail)
        try await library.close()
    }

    /// The row of an image can be stored before its movie loses the image. On a still display no
    /// later image finds that out: the recorder's next turn does, and a new image is taken.
    @Test(.timeLimit(.minutes(1))) func anImageLostAfterItsRowWasStoredIsFoundOnTheNextTurn() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Late")), commitInterval: nil)
        let clock = TestClock()
        let indexer = TextIndexer(library: library, clock: clock, reader: TestReader())
        let gate = TestSuspension()
        defer { gate.release() }
        let refuses = Mutex(true)
        let pipeline = CapturePipeline(
            library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: clock,
            storeFrame: { receiver, frame in
                await gate.suspendOnce()
                if refuses.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
                try await receiver.append(frame)
            }
        ) { _, _ in Task { .observed(nil) } }
        let image = TestImages.pixelBuffer(lines: ["Still"], width: 400, height: 300)
        let first = CaptureSample(pixelBuffer: image, displayID: 1, date: Date())
        pipeline.submit(first)
        while try await library.identifierSeeds().frame == 0 { await Task.yield() }
        try await library.commit()
        #expect(pipeline.storage == .storing && !first.outcome.didFail)
        gate.release()
        while pipeline.storage == .storing {
            await pipeline.sealOverdue()?.value
            await Task.yield()
        }
        #expect(pipeline.storage == .notStoring(.diskFull))
        #expect(first.outcome.didFail)
        #expect(try await library.frame(id: 1) == nil)
        refuses.withLock { $0 = false }
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: Date()))
        await pipeline.seal()
        try await library.commit()
        #expect(pipeline.storage == .storing)
        #expect(try await library.frame(id: 2) != nil)
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func overdueChunksAreSealedOnceBehindPendingSamples() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library"))
        let library = try Library(location: location)
        let clock = TestClock()
        let indexer = TextIndexer(library: library, clock: clock, reader: TestReader())
        let held = TestSuspension()
        defer { held.release() }
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: clock) { date in
            if date == start + 299 { await held.suspendOnce() }
            return nil
        }
        let origin = clock.now
        let image = TestImages.pixelBuffer(lines: ["Page"], width: 640, height: 360)
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: start))
        clock.advance(to: origin.advanced(by: .seconds(60)))
        // The Mac's date has moved back. The newer file is still a minute younger.
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 2, date: start - 600))
        await pipeline.sealChunks(except: [1, 2])
        clock.advance(to: origin.advanced(by: .seconds(299)))
        #expect(pipeline.sealOverdue() == nil)
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: start + 299))
        clock.advance(to: origin.advanced(by: .seconds(300)))
        let first = try #require(pipeline.sealOverdue())
        try await held.waitForArrival(during: first)
        #expect(pipeline.sealOverdue() == first)
        held.release()
        await first.value
        #expect(pipeline.unreadableFrom == start - 600)
        #expect(try library.unsealedChunks().map(\.id) == [2])
        clock.advance(to: origin.advanced(by: .seconds(359)))
        #expect(pipeline.sealOverdue() == nil)
        clock.advance(to: origin.advanced(by: .seconds(360)))
        await pipeline.sealOverdue()?.value
        #expect(pipeline.unreadableFrom == .distantFuture)
        #expect(try library.unsealedChunks().isEmpty)
        #expect(pipeline.sealOverdue() == nil)
        await indexer.drain()
        try await library.close()
    }

    /// A display that went away has its chunk finished when capture starts again without it;
    /// the chunk of a display still there stays open for its next frames.
    @Test(.timeLimit(.minutes(1))) func theChunkOfADisplayThatWentAwayIsFinished() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Pipeline-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Main"]), displayID: 1, date: Date()))
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Gone"]), displayID: 2, date: Date()))
        await pipeline.sealChunks(except: [1, 2])
        #expect(try library.unsealedChunks().count == 2)
        await pipeline.sealChunks(except: [1])
        let open = try library.unsealedChunks()
        #expect(open.count == 1)
        // Display 1's chunk was made first.
        #expect(open.first?.id == (try await library.identifierSeeds()).chunk - 1)
        await pipeline.seal()
        #expect(try library.unsealedChunks().isEmpty)
        try await library.close()
    }
}
