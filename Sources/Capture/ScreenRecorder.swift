import CoreGraphics
import Foundation
import OSLog
import Synchronization

/// Takes an image of every display at the capture interval and passes on the ones its
/// display's change filter keeps.
///
/// Each display has at most one image being taken at a time: when one is slow, the
/// display's next turns are skipped, not queued. An image that does not arrive within the
/// time limit is given up on, and so is the round of capture it belongs to: the display is
/// asked nothing more until capture is started again.
///
/// The recorder runs on a queue with a thread of its own: bringing a kept image into the
/// encoder's format waits inside the call for Core Image's render (`FrameConverter`), which
/// on the threads all tasks share would hold one of them (`QueueTaskExecutor`).
actor ScreenRecorder {
    /// An image normally arrives within a tenth of a second.
    static let imageTimeLimit: Duration = .seconds(10)

    private nonisolated let queue = DispatchSerialQueue(label: "Capture.ScreenRecorder")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private struct Target {
        let display: CaptureDisplay
        var changeFilter: ChangeFilter
        var latest: CaptureSample.Outcome?
        var isTakingImage = false
    }

    private let onTurn: @Sendable () -> Void
    private let sink: @Sendable (CaptureSample) -> Void
    private let onInterruption: @Sendable (Int) -> Void
    private let displays: @Sendable (CaptureConfiguration) async throws -> [CaptureDisplay]
    private let imageTimeLimit: Duration
    /// Measures the capture interval and the time limit.
    private let clock: any Clock<Duration>
    private let logger = Logger(subsystem: "Capture", category: "ScreenRecorder")
    private var converter: FrameConverter?
    private var targets: [CGDirectDisplayID: Target] = [:]
    private var timer: Task<Void, Never>?
    /// Submission and a preference change must agree on which side of the change a
    /// sample belongs to, even while this actor is converting the previous image.
    private let requested = Mutex(0)
    private var round = 0

    /// - Parameters:
    ///   - onTurn: Called even if no display has changed. Must not wait for storage.
    ///   - sink: Receives every kept frame.
    ///   - onInterruption: Called when an image could not be taken, for example because a display went away.
    ///   - displays: Lists the displays to take images of.
    ///   - clock: Measures the capture interval and the time limit; a test gives one it moves itself.
    init(
        imageTimeLimit: Duration = ScreenRecorder.imageTimeLimit, clock: any Clock<Duration>,
        displays: @escaping @Sendable (CaptureConfiguration) async throws -> [CaptureDisplay],
        onTurn: @escaping @Sendable () -> Void,
        sink: @escaping @Sendable (CaptureSample) -> Void, onInterruption: @escaping @Sendable (Int) -> Void
    ) {
        self.imageTimeLimit = imageTimeLimit
        self.clock = clock
        self.displays = displays
        self.onTurn = onTurn
        self.sink = sink
        self.onInterruption = onInterruption
    }

    deinit {
        timer?.cancel()
    }

    /// Invalidates images immediately, before the actor receives its next command.
    nonisolated func newRound() -> Int {
        requested.withLock { $0 += 1; return $0 }
    }

    nonisolated func isCurrent(_ round: Int) -> Bool {
        requested.withLock { $0 == round }
    }

    /// Begins taking images: one of every display before this returns, so that a display
    /// that gives none is known at once, then one every interval.
    func start(_ configuration: CaptureConfiguration, in requestedRound: Int? = nil) async throws {
        let round = requestedRound ?? newRound()
        guard isCurrent(round) else { throw CancellationError() }
        reset()
        self.round = round
        onTurn()
        var request = configuration
        request.isCurrent = { [weak self] in self?.isCurrent(round) == true }
        let found = try await displays(request)
        guard isCurrent(round) else { throw CancellationError() }
        if converter == nil { converter = FrameConverter() }
        targets = Dictionary(uniqueKeysWithValues: found.map { ($0.id, Target(display: $0, changeFilter: ChangeFilter(menuBarHeight: $0.menuBarHeight, scale: $0.scale))) })
        do {
            for display in found {
                guard isCurrent(round) else { throw CancellationError() }
                targets[display.id]?.isTakingImage = true
                let image = try await takeImage(of: display, in: round)
                guard isCurrent(round) else { throw CancellationError() }
                try keep(image, of: display.id)
                guard isCurrent(round) else { throw CancellationError() }
            }
        } catch {
            if round == self.round { reset() }
            throw error
        }
        let clock = clock
        timer = Task(priority: .utility) { [weak self] in
            await Self.takeTurns(every: .seconds(configuration.interval), on: clock) {
                guard self?.isCurrent(round) == true else { return }
                await self?.takeImages(in: round)
            }
        }
    }

    /// Calls `turn` every `interval` until the task is cancelled.
    private static func takeTurns(every interval: Duration, on clock: some Clock<Duration>, _ turn: () async -> Void) async {
        var next = clock.now
        while !Task.isCancelled {
            // A Mac that slept does not owe the turns it missed.
            next = max(next.advanced(by: interval), clock.now)
            try? await clock.sleep(until: next, tolerance: nil)
            guard !Task.isCancelled else { return }
            await turn()
        }
    }

    /// The displays images are taken of.
    var displayIDs: Set<CGDirectDisplayID> { Set(targets.keys) }

    func stop(in requestedRound: Int? = nil) {
        let round = requestedRound ?? newRound()
        guard isCurrent(round) else { return }
        reset()
    }

    private func reset() {
        timer?.cancel()
        timer = nil
        targets = [:]
    }

    /// One turn: asks for an image of every display that is not still waiting for its last
    /// one. Returns the work begun, by display.
    @discardableResult
    func takeImages(in requestedRound: Int? = nil) -> [CGDirectDisplayID: Task<Void, Never>] {
        let round = requestedRound ?? self.round
        guard round == self.round, isCurrent(round) else { return [:] }
        onTurn()
        var begun: [CGDirectDisplayID: Task<Void, Never>] = [:]
        for target in targets.values where !target.isTakingImage {
            let displayID = target.display.id
            targets[displayID]?.isTakingImage = true
            let display = target.display
            begun[displayID] = Task(priority: .utility) { [self] in
                let result: Result<ScreenImage, any Error>
                do { result = .success(try await takeImage(of: display, in: round)) } catch { result = .failure(error) }
                receive(result, of: displayID, round: round)
            }
        }
        return begun
    }

    private func takeImage(of display: CaptureDisplay, in round: Int) async throws -> ScreenImage {
        // TimeLimit schedules the operation separately, possibly after a stop.
        try await TimeLimit.run(imageTimeLimit, on: clock) { [weak self] in
            guard !Task.isCancelled, self?.isCurrent(round) == true else { throw CancellationError() }
            return try await display.takeImage()
        }
    }

    private func receive(_ result: Result<ScreenImage, any Error>, of displayID: CGDirectDisplayID, round: Int) {
        guard isCurrent(round) else { return }
        do {
            try keep(try result.get(), of: displayID)
        } catch {
            // The display stays marked as waiting: no more is asked of it in this round.
            let reason = error is TimeLimit.Exceeded ? "no image within the time limit" : error.localizedDescription
            logger.error("Could not take an image of display \(displayID): \(reason)")
            onInterruption(round)
        }
    }

    /// Lends the last image of a display that its change filter kept, the newest frame of
    /// that display before it is encoded, to `body`, which runs here, between images, so
    /// that nothing changes the image while it is read. `nil` while capture has kept none.
    func withNewestImage<Result: Sendable>(of displayID: CGDirectDisplayID, _ body: @Sendable (CGImage) -> Result) -> Result? {
        guard isCurrent(round) else { return nil }
        return targets[displayID]?.changeFilter.lastKept?.withImage(body) ?? nil
    }

    /// The way to take one image of a display for the live picture at "Now", while capture
    /// runs: the screen as it is. `nil` while nothing is recorded of the display. The image
    /// is not recorded.
    func liveSource(of displayID: CGDirectDisplayID) -> (@Sendable () async throws -> ScreenImage)? {
        guard isCurrent(round) else { return nil }
        return targets[displayID]?.display.takeLiveImage
    }

    /// Passes the image on when the display's change filter keeps it.
    private func keep(_ image: ScreenImage, of displayID: CGDirectDisplayID) throws {
        guard var target = targets[displayID], let converter else { return }
        target.isTakingImage = false
        defer { targets[displayID] = target }
        // A lost sample cannot stand for a still screen. Use the current pixels and
        // window permissions even when the display has not visibly changed.
        guard let kept = try target.changeFilter.keep(image, replacingFailedSample: target.latest?.didFail == true) else { return }
        let buffer = try converter.pixelBuffer(from: kept)
        requested.withLock { current in
            guard current == round else { return }
            let sample = CaptureSample(pixelBuffer: buffer, displayID: displayID, date: Date(), scale: target.display.scale)
            target.latest = sample.outcome
            sink(sample)
        }
    }
}
