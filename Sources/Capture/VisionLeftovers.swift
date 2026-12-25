import Foundation
import OSLog
import Synchronization

/// Clears what Vision leaves in memory while text is read now and then.
///
/// Vision unloads the models of its request-handler API about 5 s after a reading and loads
/// them again for the next one. Each time, a few small pieces of memory stay behind, which
/// count as the app's and are never used again: with a screen to read every few seconds, some
/// 250 MB an hour (`Documentation/Lessons.md`, "Vision leaves memory behind each time it
/// unloads its text reader"). Vision frees them when it lets go of its text reader, which it
/// does by itself only when the process ends. So it is told to, `interval` after the first
/// reading since the last time, while no request runs: a request that runs is waited for, and
/// one that comes meanwhile waits, about 0.2 s. The next reading then makes the reader anew,
/// which costs about as much as reading a small part of a screen, and reads the same text.
/// While nothing is read, nothing is scheduled. While a request hangs in Vision, nothing is
/// cleared.
nonisolated final class VisionLeftovers: Sendable {
    /// How long leftovers may gather: at most some 25 MB in this time, for a cost that does not
    /// show beside that of the readings.
    static let interval: Duration = .seconds(5 * 60)
    /// How long requests wait for a clearing. Past it they go on, and nothing more is cleared
    /// until that clearing has ended.
    static let clearingTimeLimit: Duration = .seconds(5)

    private struct State {
        /// The requests that run now, of both of Vision's APIs.
        var requests = 0
        /// Whether a clearing is to come: after `interval`, or once no request runs.
        var isScheduled = false
        var isDue = false
        /// Whether requests wait for a clearing.
        var isClearing = false
        /// Whether a clearing goes on past its time limit.
        var isStuck = false
        /// The requests that wait for the clearing to end.
        var waiting: [CheckedContinuation<Void, Never>] = []

        /// Whether the clearing begins now.
        mutating func beginsClearing() -> Bool {
            guard isDue, requests == 0, !isClearing, !isStuck else { return false }
            isDue = false
            isScheduled = false
            isClearing = true
            return true
        }
    }

    private let state = Mutex(State())
    private let clock: any Clock<Duration>
    private let clear: @Sendable () -> Void

    /// - Parameter clear: Has Vision let go of its readers. Called while no request runs.
    init(clock: any Clock<Duration>, clear: @escaping @Sendable () -> Void) {
        self.clock = clock
        self.clear = clear
    }

    /// Runs a request to Vision, never during a clearing, and has what it leaves cleared later.
    func whileReading<Result>(_ request: () async throws -> sending Result) async rethrows -> sending Result {
        await begin()
        defer { end() }
        return try await request()
    }

    private func begin() async {
        // A clearing that ends admits the requests that waited for it.
        await withCheckedContinuation { continuation in
            let begins = state.withLock { state in
                if state.isClearing {
                    state.waiting.append(continuation)
                    return false
                }
                state.requests += 1
                return true
            }
            if begins { continuation.resume() }
        }
    }

    private func end() {
        let (schedules, clears) = state.withLock { state in
            state.requests -= 1
            if state.beginsClearing() { return (false, true) }
            defer { state.isScheduled = true }
            return (!state.isScheduled, false)
        }
        if schedules { schedule() }
        if clears { startClearing() }
    }

    private func schedule() {
        // Nothing cancels this task, so the sleep does not fail.
        Task(priority: .utility) {
            try? await clock.sleep(for: Self.interval, tolerance: .seconds(30))
            let clears = state.withLock { state in
                state.isDue = true
                return state.beginsClearing()
            }
            if clears { startClearing() }
        }
    }

    /// At a priority at which it is done at once: a request that someone waits for may come.
    private func startClearing() {
        Task(priority: .userInitiated) {
            let limit = Task {
                try await clock.sleep(for: Self.clearingTimeLimit)
                Self.logger.error("Vision did not let go of its text reader in time; text is read on, and what Vision leaves in memory stays")
                admitRequests(isStuck: true)
            }
            await withTaskExecutorPreference(thread) { clear() }
            limit.cancel()
            _ = await limit.result
            admitRequests(isStuck: false)
        }
    }

    private func admitRequests(isStuck: Bool) {
        let waiting = state.withLock { state in
            state.isClearing = false
            state.isStuck = isStuck
            state.requests += state.waiting.count
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    /// Whether a clearing waits for the requests that run.
    var isDue: Bool { state.withLock { $0.isDue } }
    /// How many requests wait for a clearing.
    var waitingRequests: Int { state.withLock { $0.waiting.count } }

    /// The call waits inside itself, so it is not made on the threads that tasks share.
    private let thread = QueueTaskExecutor(label: "Capture.VisionLeftovers")

    /// Has Vision let go of the models and readers it keeps for the process. Only a private
    /// call does so. Without it the leftovers stay until the app quits, and the log says so.
    static func releaseVisionsReaders() {
        guard let sessionType, let session = sessionType.perform(globalSession)?.takeUnretainedValue() else { return }
        _ = session.perform(releaseCachedResources)
    }

    private static let logger = Logger(subsystem: "Capture", category: "VisionLeftovers")
    private static let globalSession = NSSelectorFromString("globalSession")
    private static let releaseCachedResources = NSSelectorFromString("releaseCachedResources")

    /// The class of the session in which Vision keeps the readers of every request handler of
    /// the process. Looked up once, so that the log says once when it is missing.
    private static let sessionType: NSObject.Type? = {
        guard let type = NSClassFromString("VNSession") as? NSObject.Type,
              type.responds(to: globalSession), type.instancesRespond(to: releaseCachedResources),
              type.perform(globalSession) != nil else {
            logger.error("Vision has no VNSession with globalSession and releaseCachedResources as expected; the memory its text reader leaves behind stays until the app quits")
            return nil
        }
        return type
    }()
}
