import CoreGraphics
import Foundation
import OSLog

/// Takes an image of every display at the capture interval and passes on the ones its
/// display's change filter keeps.
///
/// Each display has at most one image being taken at a time: when one is slow, the
/// display's next turns are skipped, not queued. An image that does not arrive within the
/// time limit is given up on, and so is the round of capture it belongs to: the display is
/// asked nothing more until capture is started again.
actor ScreenRecorder {
    /// An image normally arrives within a tenth of a second.
    static let imageTimeLimit: Duration = .seconds(10)

    private struct Target {
        let display: CaptureDisplay
        var changeFilter: ChangeFilter
        var isTakingImage = false
    }

    private let sink: @Sendable (CaptureSample) -> Void
    private let onInterruption: @Sendable () -> Void
    private let displays: @Sendable (CaptureConfiguration) async throws -> [CaptureDisplay]
    private let imageTimeLimit: Duration
    /// Measures the capture interval and the time limit.
    private let clock: any Clock<Duration>
    private let logger = Logger(subsystem: "Capture", category: "ScreenRecorder")
    private var converter: FrameConverter?
    private var targets: [CGDirectDisplayID: Target] = [:]
    private var timer: Task<Void, Never>?
    /// Raised whenever capture stops or starts; an image asked for before then is dropped when it arrives.
    private var round = 0

    /// - Parameters:
    ///   - sink: Receives every kept frame.
    ///   - onInterruption: Called when an image could not be taken, for example because a display went away.
    ///   - displays: Lists the displays to take images of.
    ///   - clock: Measures the capture interval and the time limit; a test gives one it moves itself.
    init(
        imageTimeLimit: Duration = ScreenRecorder.imageTimeLimit, clock: any Clock<Duration>,
        displays: @escaping @Sendable (CaptureConfiguration) async throws -> [CaptureDisplay],
        sink: @escaping @Sendable (CaptureSample) -> Void, onInterruption: @escaping @Sendable () -> Void
    ) {
        self.imageTimeLimit = imageTimeLimit
        self.clock = clock
        self.displays = displays
        self.sink = sink
        self.onInterruption = onInterruption
    }

    deinit {
        timer?.cancel()
    }

        /// Begins taking images: one of every display before this returns, so that a display
    /// that gives none is known at once, then one every interval.
    func start(_ configuration: CaptureConfiguration) async throws {
        stop()
        let round = self.round
        let found = try await displays(configuration)
        guard round == self.round else { return }
        if converter == nil { converter = FrameConverter() }
        targets = Dictionary(uniqueKeysWithValues: found.map { ($0.id, Target(display: $0, changeFilter: ChangeFilter(menuBarHeight: $0.menuBarHeight, scale: $0.scale))) })
        do {
            for display in found {
                targets[display.id]?.isTakingImage = true
                let image = try await TimeLimit.run(imageTimeLimit, on: clock, display.takeImage)
                guard round == self.round else { return }
                try keep(image, of: display.id)
            }
        } catch {
            if round == self.round { stop() }
            throw error
        }
        let clock = clock
        timer = Task(priority: .utility) { [weak self] in
            await Self.takeTurns(every: .seconds(configuration.interval), on: clock) { await self?.takeImages() }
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

    func stop() {
        round += 1
        timer?.cancel()
        timer = nil
        targets = [:]
    }

    /// One turn: asks for an image of every display that is not still waiting for its last
    /// one. Returns the work begun, by display.
    @discardableResult
    func takeImages() -> [CGDirectDisplayID: Task<Void, Never>] {
        let round = self.round
        var begun: [CGDirectDisplayID: Task<Void, Never>] = [:]
        for target in targets.values where !target.isTakingImage {
            let displayID = target.display.id
            targets[displayID]?.isTakingImage = true
            let limit = imageTimeLimit, clock = clock, takeImage = target.display.takeImage
            begun[displayID] = Task(priority: .utility) { [weak self] in
                let result: Result<ScreenImage, any Error>
                do { result = .success(try await TimeLimit.run(limit, on: clock, takeImage)) } catch { result = .failure(error) }
                await self?.receive(result, of: displayID, round: round)
            }
        }
        return begun
    }

    private func receive(_ result: Result<ScreenImage, any Error>, of displayID: CGDirectDisplayID, round: Int) {
        guard round == self.round else { return }
        do {
            try keep(try result.get(), of: displayID)
        } catch {
            // The display stays marked as waiting: no more is asked of it in this round.
            let reason = error is TimeLimit.Exceeded ? "no image within the time limit" : error.localizedDescription
            logger.error("Could not take an image of display \(displayID): \(reason)")
            onInterruption()
        }
    }

    /// Lends the last image of a display that its change filter kept, the newest frame of
    /// that display before it is encoded, to `body`, which runs here, between images, so
    /// that nothing changes the image while it is read. `nil` while capture has kept none.
    func withNewestImage<Result: Sendable>(of displayID: CGDirectDisplayID, _ body: @Sendable (CGImage) -> Result) -> Result? {
        targets[displayID]?.changeFilter.lastKept?.withImage(body) ?? nil
    }

    /// Passes the image on when the display's change filter keeps it.
    private func keep(_ image: ScreenImage, of displayID: CGDirectDisplayID) throws {
        guard var target = targets[displayID], let converter else { return }
        target.isTakingImage = false
        defer { targets[displayID] = target }
        guard let kept = try target.changeFilter.keep(image) else { return }
        sink(CaptureSample(pixelBuffer: try converter.pixelBuffer(from: kept), displayID: displayID, date: Date(), scale: target.display.scale))
    }
}
