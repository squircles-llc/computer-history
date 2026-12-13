import CoreGraphics
import CoreVideo
import Foundation
import os
import Testing
@testable import App

/// The recorder with displays that are given to it, not the system's.
struct ScreenRecorderTests {
    /// Displays whose images are what the test says, and which can be made not to answer.
    private nonisolated final class Screens: Sendable {
        struct State: Sendable {
            var displayIDs: [CGDirectDisplayID] = [1]
            var sizes: [CGDirectDisplayID: (width: Int, height: Int)] = [:]
            var marks: [CGDirectDisplayID: Int] = [:]
            var requestCounts: [CGDirectDisplayID: Int] = [:]
            var held: [CGDirectDisplayID: [CheckedContinuation<Void, Never>]] = [:]
            /// Who waits for a request of each display to be held.
            var heldWaiters: [CGDirectDisplayID: [CheckedContinuation<Void, Never>]] = [:]
            var holding: Set<CGDirectDisplayID> = []
            var failing: Set<CGDirectDisplayID> = []
            var samples: [(displayID: CGDirectDisplayID, width: Int, height: Int, scale: Double?)] = []
            var turns = 0
            var interruptionCount = 0
        }
        struct Refused: Error {}

        let state = OSAllocatedUnfairLock(initialState: State())

        func displays(_ configuration: CaptureConfiguration) -> [CaptureDisplay] {
            state.withLock { $0.displayIDs }.map { id in
                CaptureDisplay(id: id, scale: Double(id), menuBarHeight: 0) { [self] in
                    // The request is counted and, while the display is held, kept in one step,
                    // so that a release or a count never comes between the two.
                    await withCheckedContinuation { continuation in
                        let (isHeld, waiters) = state.withLock { state in
                            state.requestCounts[id, default: 0] += 1
                            guard state.holding.contains(id) else { return (false, [CheckedContinuation<Void, Never>]()) }
                            state.held[id, default: []].append(continuation)
                            defer { state.heldWaiters[id] = nil }
                            return (true, state.heldWaiters[id] ?? [])
                        }
                        waiters.forEach { $0.resume() }
                        if !isHeld { continuation.resume() }
                    }
                    let (size, mark, fails) = state.withLock { ($0.sizes[id] ?? (400, 300), $0.marks[id] ?? 0, $0.failing.contains(id)) }
                    if fails { throw Refused() }
                    // Each mark is a block of 2,000 pixels in another place: enough to keep the frame.
                    return try ScreenImage(TestImages.screenImage(width: size.0, height: size.1) { context in
                        context.setFillColor(.black)
                        context.fill(CGRect(x: 0, y: mark * 10, width: 200, height: mark == 0 ? 0 : 10))
                    })
                }
            }
        }

        /// A recorder whose time passes only when the test moves `clock`: no time limit is
        /// reached unless the test says it passes.
        func recorder(imageTimeLimit: Duration = .seconds(10), clock: TestClock = TestClock()) -> ScreenRecorder {
            ScreenRecorder(
                imageTimeLimit: imageTimeLimit, clock: clock, displays: { [self] in displays($0) },
                onTurn: { [state] in state.withLock { $0.turns += 1 } },
                sink: { [state] sample in
                    let (width, height) = sample.pixelBuffer.withUnsafeBuffer { (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)) }
                    state.withLock { $0.samples.append((sample.displayID, width, height, sample.scale)) }
                },
                onInterruption: { [state] _ in state.withLock { $0.interruptionCount += 1 } }
            )
        }

        func release(_ id: CGDirectDisplayID) {
            let held = state.withLock { state in
                state.holding.remove(id)
                defer { state.held[id] = nil }
                return state.held[id] ?? []
            }
            held.forEach { $0.resume() }
        }

        /// Returns once a request of the display is held.
        func requestHeld(_ id: CGDirectDisplayID) async {
            await withCheckedContinuation { continuation in
                let isHeld = state.withLock { state in
                    if state.held[id]?.isEmpty == false { return true }
                    state.heldWaiters[id, default: []].append(continuation)
                    return false
                }
                if isHeld { continuation.resume() }
            }
        }

        var sampleDisplays: [CGDirectDisplayID] { state.withLock { $0.samples.map(\.displayID) } }
    }

    /// One turn of the recorder, waited for to its end.
    private func turn(_ recorder: ScreenRecorder) async {
        for task in await recorder.takeImages().values { await task.value }
    }

    /// The interval is long: the tests take the turns themselves.
    private let configuration = CaptureConfiguration(interval: 3600)

    @Test(.timeLimit(.minutes(1))) func aFailedSampleOnlyInvalidatesItsOwnDisplayImage() async throws {
        let screens = Screens()
        screens.state.withLock { $0.displayIDs = [1, 2] }
        let submissions = OSAllocatedUnfairLock(initialState: [CGDirectDisplayID: [CaptureSample.Outcome]]())
        let recorder = ScreenRecorder(
            clock: TestClock(), displays: { screens.displays($0) }, onTurn: {},
            sink: { sample in submissions.withLock { $0[sample.displayID, default: []].append(sample.outcome) } },
            onInterruption: { _ in Issue.record("Unexpected interruption") }
        )
        try await recorder.start(configuration)
        let first = try #require(submissions.withLock { $0[1]?.first })
        screens.state.withLock { $0.marks[1] = 2 }
        await turn(recorder)
        first.fail()
        await turn(recorder)
        #expect(submissions.withLock { $0.mapValues(\.count) } == [1: 2, 2: 1])
        let latest = try #require(submissions.withLock { $0[1]?.last })
        latest.fail()
        await turn(recorder)
        await turn(recorder)
        #expect(submissions.withLock { $0.mapValues(\.count) } == [1: 3, 2: 1])

        let old = try #require(submissions.withLock { $0[2]?.first })
        await recorder.stop()
        await turn(recorder)
        try await recorder.start(configuration)
        old.fail()
        await turn(recorder)
        #expect(submissions.withLock { $0.mapValues(\.count) } == [1: 4, 2: 2])
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func onlyTheCurrentRoundCanSubmitImagesOrStopCapture() async throws {
        let screens = Screens()
        let recorder = screens.recorder()
        screens.state.withLock { $0.holding = [1] }
        let old = recorder.newRound()
        let starting = Task { try await recorder.start(configuration, in: old) }
        await screens.requestHeld(1)
        let next = recorder.newRound()
        screens.release(1)
        await #expect(throws: CancellationError.self) { try await starting.value }
        #expect(screens.sampleDisplays.isEmpty)

        try await recorder.start(configuration, in: next)
        await recorder.stop(in: old)
        screens.state.withLock { $0.marks[1] = 1 }
        await turn(recorder)
        #expect(screens.sampleDisplays == [1, 1])
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func everyDisplayGivesItsOwnFramesAndOnlyWhenItChanged() async throws {
        let screens = Screens()
        screens.state.withLock {
            $0.displayIDs = [1, 2]
            $0.sizes = [1: (400, 300), 2: (640, 200)]
        }
        let recorder = screens.recorder()
        try await recorder.start(configuration)
        // Starting takes one image of each display, and a first image is always kept.
        #expect(screens.state.withLock { $0.turns } == 1)
        #expect(Set(screens.sampleDisplays) == [1, 2])
        let samples = screens.state.withLock { $0.samples }
        #expect(samples.first { $0.displayID == 1 }.map { [$0.width, $0.height] } == [400, 300])
        #expect(samples.first { $0.displayID == 2 }.map { [$0.width, $0.height] } == [640, 200])
        #expect(samples.first { $0.displayID == 2 }?.scale == 2)

        // Nothing changed: each display is asked once more and nothing is passed on.
        await turn(recorder)
        #expect(screens.state.withLock { $0.turns } == 2)
        #expect(screens.state.withLock { $0.requestCounts } == [1: 2, 2: 2])
        #expect(screens.sampleDisplays.count == 2)
        // One display changed: only its frame is passed on.
        screens.state.withLock { $0.marks[2] = 1 }
        await turn(recorder)
        #expect(screens.sampleDisplays.count == 3)
        #expect(screens.sampleDisplays.last == 2)
        await recorder.stop()
        #expect(await recorder.takeImages().isEmpty)
    }

    /// The newest kept image of a display is lent as it is held, without a new image being
    /// taken, and only while capture runs.
    @Test(.timeLimit(.minutes(1))) func theNewestKeptImageIsLentAsHeld() async throws {
        let screens = Screens()
        screens.state.withLock { $0.marks[1] = 1 }
        let recorder = screens.recorder()
        try await recorder.start(configuration)
        // Mark 1 is a black block 10 pixels up from the bottom of a white 400 × 300 image.
        let first = CGRect(x: 0, y: 10.0 / 300, width: 0.5, height: 10.0 / 300)
        let second = CGRect(x: 0, y: 20.0 / 300, width: 0.5, height: 10.0 / 300)
        func brightness() async -> [Double?]? {
            await recorder.withNewestImage(of: 1) { image in [first, second].map { BackdropTone.brightness(of: image, in: $0) } }
        }
        let requests = screens.state.withLock { $0.requestCounts[1] }
        let lent = try #require(await brightness())
        #expect(try #require(lent[0]) < 0.05)
        #expect(try #require(lent[1]) > 0.95)
        #expect(screens.state.withLock { $0.requestCounts[1] } == requests)
        #expect(await recorder.withNewestImage(of: 2) { _ in true } == nil)

        // A new image kept replaces it.
        screens.state.withLock { $0.marks[1] = 2 }
        await turn(recorder)
        let kept = try #require(await brightness())
        #expect(try #require(kept[0]) > 0.95)
        #expect(try #require(kept[1]) < 0.05)

        await recorder.stop()
        #expect(await brightness() == nil)
    }

    @Test(.timeLimit(.minutes(1))) func displaysThatComeAndGoAreFollowedWhenCaptureStartsAgain() async throws {
        let screens = Screens()
        let recorder = screens.recorder()
        try await recorder.start(configuration)
        #expect(screens.sampleDisplays == [1])
        // A second display is connected; the first one's picture is new to the round and kept again.
        screens.state.withLock { $0.displayIDs = [1, 2] }
        try await recorder.start(configuration)
        #expect(Set(screens.sampleDisplays.suffix(2)) == [1, 2])
        // The first display goes away.
        screens.state.withLock { $0.displayIDs = [2] }
        try await recorder.start(configuration)
        let before = screens.state.withLock { $0.requestCounts }
        await turn(recorder)
        let after = screens.state.withLock { $0.requestCounts }
        #expect(after[1] == before[1])
        #expect(after[2] == (before[2] ?? 0) + 1)
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aSlowImageIsNotAskedForAgainAndHoldsUpNoOtherDisplay() async throws {
        let screens = Screens()
        screens.state.withLock { $0.displayIDs = [1, 2] }
        let recorder = screens.recorder()
        try await recorder.start(configuration)
        screens.state.withLock {
            $0.holding = [1]
            $0.marks = [1: 1, 2: 1]
        }
        let first = await recorder.takeImages()
        #expect(first.count == 2)
        await first[2]?.value
        await screens.requestHeld(1)
        // While display 1 has not answered, three more turns ask only display 2.
        for mark in 2...4 {
            screens.state.withLock { $0.marks[2] = mark }
            let tasks = await recorder.takeImages()
            #expect(Array(tasks.keys) == [2])
            await tasks[2]?.value
        }
        #expect(screens.state.withLock { $0.requestCounts } == [1: 2, 2: 5])
        #expect(screens.sampleDisplays.filter { $0 == 2 }.count == 5)
        // Its image arrives at last and is kept; the display takes its turns again.
        screens.release(1)
        await first[1]?.value
        #expect(screens.sampleDisplays.filter { $0 == 1 }.count == 2)
        await turn(recorder)
        #expect(screens.state.withLock { $0.requestCounts }[1] == 3)
        #expect(screens.state.withLock { $0.interruptionCount } == 0)
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func anImageThatNeverComesIsGivenUpOnAndReported() async throws {
        let screens = Screens()
        let clock = TestClock()
        let limit = ScreenRecorder.imageTimeLimit
        let recorder = screens.recorder(imageTimeLimit: limit, clock: clock)
        try await recorder.start(configuration)
        screens.state.withLock { $0.holding = [1] }
        let begun = await recorder.takeImages()
        // The time limit passes while the image is awaited.
        await clock.advance(by: limit)
        for task in begun.values { await task.value }
        #expect(screens.state.withLock { $0.interruptionCount } == 1)
        // The display is not asked again until capture starts again.
        #expect(await recorder.takeImages().isEmpty)
        // Starting again while it still does not answer fails once the limit passes.
        let starting = Task { try await recorder.start(configuration) }
        await clock.advance(by: limit)
        await #expect(throws: TimeLimit.Exceeded.self) { try await starting.value }
        // Once it answers, starting again works, and the image that came too late is dropped.
        // No time passes from here on, so no limit is reached however long the images take.
        screens.release(1)
        try await recorder.start(configuration)
        await turn(recorder)
        #expect(screens.state.withLock { $0.interruptionCount } == 1)
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func anImageThatFailsIsReported() async throws {
        let screens = Screens()
        let recorder = screens.recorder()
        try await recorder.start(configuration)
        screens.state.withLock { $0.failing = [1] }
        await turn(recorder)
        #expect(screens.state.withLock { $0.interruptionCount } == 1)
        await #expect(throws: Screens.Refused.self) { try await recorder.start(configuration) }
        await recorder.stop()
    }
}
