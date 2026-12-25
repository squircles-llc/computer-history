import Foundation
import Synchronization
import os

/// The delay between attempts after repeated failures, of frames and of loading the
/// transcription model. An open search retries a frame once.
nonisolated struct FrameRetry: Sendable {
    static let initialDelay = Duration.seconds(4)
    private(set) var delay = Duration.zero

    mutating func advance() {
        delay = min(.seconds(60), max(Self.initialDelay, delay * 2))
    }
}

/// The order in which a background indexer works on frames, and the priority it works at.
///
/// One rule holds for every frame: one piece of work at a time (a frame just captured, or a batch
/// of those that wait), the newest first, at background priority, where the system runs work only when nothing else wants the processor and on its
/// efficiency cores.
///
/// A frame just captured is the newest there is, and its image is still in memory, so it is
/// done from there, before any frame that must be decoded from its chunk. The newest
/// `maximumCapturedCount` captured frames are held; an older one is let go and stays waiting
/// in the library, as every frame does until it is done. The frames that wait in the library
/// (let go, failed, or all of them when new models or new code make what is stored again) are
/// done when asked (`doWaitingFrames`, which the system's scheduler calls through
/// `WaitingWork`), a batch at a time until none is left; a batch stops before its next frame
/// as soon as a captured frame waits. They are done at the priority of who asked, as a wait
/// raises what it waits for, and so are the frames just captured that come before them: the
/// system's scheduler asks at background priority. A frame that failed is passed over
/// for the rest of the request. Repeated model failures defer scheduled work and release
/// queued images until another capture or request after a delay. A search can try at once.
///
/// The frames of a chunk that still wait when it is sealed are done next, without being asked
/// for by the system's scheduler (`beginWaitingFrames(since:)`), before those that wait from
/// earlier times.
///
/// The rule has two exceptions. The first is for a queue that is late. Other background work,
/// such as Spotlight's when a disk is indexed, can fill the efficiency cores for hours, and
/// work at background priority then all but stops. So when the frames of a sealed chunk still
/// wait after `Lateness.patience`, frames are done at utility priority until those are done.
///
/// The second is the raise, for the time someone looks for what was recorded
/// in the last minutes (`raise(since:)`): until `lower()`, the frames captured since a given
/// time are done at user-initiated priority, those that wait in the library too, without
/// being asked for. The frame in work is raised with them. The raise is for the user's own
/// action, a search, and must be prompt also while every core is busy: work of default
/// priority goes before utility priority, and with it before a raise to that.
///
/// Work that is given up is stopped, also the frame in work: frames that are not done stay
/// waiting in the library.
nonisolated final class FrameWorkQueue<Job: Sendable>: Sendable {
    /// What became of a batch of the frames that wait in the library.
    enum BatchOutcome: Sendable {
        /// Frames were done, or the batch stopped early: more may wait.
        case continuing
        /// A value to hand to the next batch of this run after a capture.
        case interrupted(any Sendable)
        /// These frames failed, such as those of a chunk that could not be decoded now. Leave
        /// them waiting for the next request and try the others.
        case skipped([Int64])
        /// No more frames to try.
        case finished
        /// The work failed for a reason that is not the frame's, such as a busy Neural
        /// Engine, failing models or the library: it would fail for the next frame too.
        case failed

        var continues: Bool {
            switch self {
            case .continuing, .interrupted: true
            default: false
            }
        }
    }

    /// Which stored frames to try in a run. A failure on one image cannot block every
    /// older frame, or make the run select that image over and over.
    struct Batch: Sendable {
        let since: Date?
        private(set) var skipped: [Int64] = []

        /// Taking the value releases it from every copy of the batch, including
        /// the one the queue holds until all the frames in this batch are done.
        fileprivate var saved: OSAllocatedUnfairLock<(any Sendable)?>?

        func takeSaved() -> (any Sendable)? {
            saved?.withLock { value in
                defer { value = nil }
                return value
            }
        }

        /// Whether the run finished its work, or nil when it has another batch to do.
        fileprivate mutating func result(after outcome: BatchOutcome) -> Bool? {
            saved = nil
            switch outcome {
            case .continuing: return nil
            case .interrupted(let value):
                saved = OSAllocatedUnfairLock(initialState: value)
                return nil
            case .skipped(let ids):
                skipped.append(contentsOf: ids)
                return nil
            case .finished: return skipped.isEmpty
            case .failed: return false
            }
        }
    }

    /// Does a frame just captured.
    typealias CapturedWork = @Sendable (Job) async -> Void
    /// Does up to `limit` of the frames in the batch, newest first, and stops before the next frame once
    /// `shouldStop` returns `true`.
    typealias WaitingWork = @Sendable (_ limit: Int, _ batch: Batch, _ shouldStop: @escaping @Sendable () -> Bool) async -> BatchOutcome

    /// A request to do the frames that wait in the library.
    private struct Request: Sendable {
        let identifier: Int
        /// The priority of who asked: their batches are done at it.
        let priority: TaskPriority
        let shouldDefer: @Sendable () -> Bool
        /// Waits to hear how the request ended; `nil` when nobody does.
        let continuation: CheckedContinuation<Bool, Never>?
        /// When the frames of a sealed chunk began to wait for it; `nil` for a request of all that wait.
        var begunAt: Duration?
        var batch: Batch
    }

    /// The raise in force.
    private struct Raise: Sendable {
        let identifier: Int
        var batch: Batch
        /// Waits to hear that no frame captured since `since` waits in the library. `nil`
        /// once it has heard: from then on only frames just captured are raised.
        var continuation: CheckedContinuation<Bool, Never>?
    }

    private struct State: Sendable {
        var captured: CapturedWork?
        var waiting: WaitingWork?
        /// The frames just captured, the newest last.
        var jobs: [Job] = []
        /// Those for the frames of sealed chunks come first.
        var requests: [Request] = []
        /// What requests for the frames of sealed chunks left when they failed or were given up:
        /// from when on frames may wait, and since when. The next such request takes it over.
        var left: (since: Date, begunAt: Duration)?
        var raise: Raise?
        /// The one piece of work begun and not ended.
        var inWork: Task<Void, Never>?
        /// Whether the piece in work is a frame just captured.
        var isCapturedInWork = false
        var identifierCount = 0
        /// The delay after the next model failure, and when the current delay ends.
        var retry = FrameRetry()
        var retryAt: Duration?

        mutating func discardSavedWork() {
            if !requests.isEmpty { requests[0].batch.saved = nil }
            raise?.batch.saved = nil
        }

        /// Keeps what a request for the frames of a sealed chunk leaves for the next one.
        mutating func leave(_ request: Request) {
            guard let since = request.batch.since, let begunAt = request.begunAt else { return }
            left = (min(since, left?.since ?? since), min(begunAt, left?.begunAt ?? begunAt))
        }

        mutating func makeIdentifier() -> Int {
            identifierCount += 1
            return identifierCount
        }
    }

    /// How many of the frames that wait in the library are looked up at a time.
    private static var batchSize: Int { 60 }

    private let elapsed: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let maximumCapturedCount: Int
    private let state = Mutex(State())

    init(maximumCapturedCount: Int, clock: some Clock<Duration>) {
        self.maximumCapturedCount = maximumCapturedCount
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
    }

    /// Tell an isolated failure from a service that cannot run on any frame. Try the next
    /// frame as usual. On repeated failures apply capped exponential backoff, starting at
    /// four seconds. The next capture or scheduled batch after the delay
    /// tries again, without a timer or a pixel buffer held while waiting. A search always
    /// gets its own immediate attempt.
    func modelFailed() {
        state.withLock { state in
            guard !Task.isCancelled else { return }
            state.discardSavedWork()
            if state.retry.delay > .zero {
                state.retryAt = elapsed() + state.retry.delay
                state.jobs.removeAll()
            }
            state.retry.advance()
        }
    }

    /// Only a real frame runs the models on the inputs that failed. A successful warm-up
    /// or a batch that found no frames says nothing about their recovery.
    func modelSucceeded() {
        state.withLock { state in
            state.retry = FrameRetry()
            state.retryAt = nil
        }
    }

    private func isDeferring(_ state: borrowing State) -> Bool {
        guard let retryAt = state.retryAt else { return false }
        return elapsed() < retryAt
    }

    /// Gives the work. Called once, by the indexer that owns the queue, before anything else.
    func start(captured: @escaping CapturedWork, waiting: @escaping WaitingWork) {
        state.withLock {
            $0.captured = captured
            $0.waiting = waiting
        }
    }

    /// Adds a frame just captured. When too many are held, the oldest is let go.
    /// During a delay all frames are left in the library.
    func enqueue(_ job: Job) {
        state.withLock { state in
            guard !isDeferring(state) else { return }
            // Complete the captures already queued together, such as one per
            // display. Further arrivals could delay stored work indefinitely.
            if state.isCapturedInWork { state.discardSavedWork() }
            // A search can stay open after its initial pass. If a new
            // capture then waits behind a scheduled frame, raise the frame
            // in its way just as when the search began.
            if state.raise != nil, !state.isCapturedInWork { state.inWork?.escalatePriority(to: .userInitiated) }
            raiseWorkIfLate(state)
            state.jobs.append(job)
            if state.jobs.count > maximumCapturedCount { state.jobs.removeFirst() }
            beginNext(&state)
        }
    }

    /// A stored frame can have several serial requests. At a request boundary
    /// its task can service one capture inline, keeping priority, cancellation
    /// and the partial result. Leave another turn for the stored frame even
    /// if captures keep arriving. A raise already runs the requests together.
    func takeCaptureBetweenRequests() -> Job? {
        state.withLock { state in
            guard !Task.isCancelled, !state.isCapturedInWork, state.raise == nil else { return nil }
            return state.jobs.popLast()
        }
    }

    /// Does the frames that wait in the library, between frames just captured, until none
    /// is left. Returns `false` when it stopped before that: the work failed, `shouldDefer`
    /// returned `true`, or the work was given up.
    func doWaitingFrames(shouldDefer: @escaping @Sendable () -> Bool) async -> Bool {
        // Who waits on a continuation raises nothing, so the batches are made at the asker's
        // priority (`Task.currentPriority`, a raise included), and the piece in work, which is
        // in their way, is raised to it.
        let priority = Task.currentPriority
        return await withCheckedContinuation { continuation in
            state.withLock { state in
                state.requests.append(Request(identifier: state.makeIdentifier(), priority: priority, shouldDefer: shouldDefer, continuation: continuation, batch: Batch(since: nil)))
                state.inWork?.escalatePriority(to: priority)
                beginNext(&state)
            }
        }
    }

    /// Has the frames captured since `date` that wait in the library done, after those asked
    /// for this way before and ahead of all others that wait, and returns at once: at background
    /// priority, and at utility priority once they have waited for `Lateness.patience`. Those that fail
    /// go on waiting.
    func beginWaitingFrames(since date: Date) {
        state.withLock { state in
            let now = elapsed()
            let left = state.left
            state.left = nil
            let index = state.requests.firstIndex { $0.batch.since == nil } ?? state.requests.endIndex
            state.requests.insert(Request(
                identifier: state.makeIdentifier(), priority: .background, shouldDefer: { false }, continuation: nil,
                begunAt: left?.begunAt ?? now, batch: Batch(since: min(date, left?.since ?? date))
            ), at: index)
            // A request that is no longer the first keeps no frame for when its turn comes.
            if state.requests.indices.contains(index + 1) { state.requests[index + 1].batch.saved = nil }
            raiseWorkIfLate(state)
            beginNext(&state)
        }
        // Also when no frame comes any more that would find the queue late.
        Task(priority: .utility) { [weak self, sleep] in
            try? await sleep(Lateness.patience)
            self?.state.withLock { self?.raiseWorkIfLate($0) }
        }
    }

    /// Whether the frames of a sealed chunk have waited too long.
    private func isLate(_ state: borrowing State) -> Bool {
        let now = elapsed()
        return state.requests.contains { request in request.begunAt.map { now - $0 >= Lateness.patience } ?? false }
    }

    /// Raises the piece in work when the queue is late: it was perhaps begun before.
    private func raiseWorkIfLate(_ state: borrowing State) {
        if isLate(state) { state.inWork?.escalatePriority(to: .utility) }
    }

    /// Raises the frames captured since `date`, until `lower()`. Returns `true` once none of
    /// them waits in the library, and `false` when that cannot be said: the work failed or
    /// was given up, or the raise ended or was replaced by another before.
    func raise(since date: Date) async -> Bool {
        await withCheckedContinuation { continuation in
            let replaced = state.withLock { state -> CheckedContinuation<Bool, Never>? in
                guard !Task.isCancelled else { return continuation }
                let replaced = state.raise?.continuation
                state.discardSavedWork()
                state.raise = Raise(identifier: state.makeIdentifier(), batch: Batch(since: date), continuation: continuation)
                // Whatever frame is in work is in the way of the raised ones, or one of them.
                state.inWork?.escalatePriority(to: .userInitiated)
                beginNext(&state)
                return replaced
            }
            replaced?.resume(returning: false)
        }
    }

    /// Ends the raise. The frame in work keeps the priority it has.
    func lower() {
        let waiting = state.withLock { state in
            defer { state.raise = nil }
            return state.raise?.continuation
        }
        waiting?.resume(returning: false)
    }

    /// Gives up the work that waits, and cancels the frame in work. The frames stay waiting
    /// in the library. A delay ends, so that the next frame is tried at once.
    func giveUp() {
        let (requests, raised) = state.withLock { state in
            defer {
                for request in state.requests { state.leave(request) }
                state.requests = []
                state.raise?.continuation = nil
                state.raise?.batch.saved = nil
            }
            state.jobs = []
            state.retry = FrameRetry()
            state.retryAt = nil
            state.inWork?.cancel()
            return (state.requests, state.raise?.continuation)
        }
        for request in requests { request.continuation?.resume(returning: false) }
        raised?.resume(returning: false)
    }

    /// Returns once no frame just captured waits or is in work, done or given up: when the
    /// piece of work in work ends and no captured frame waits. Each piece waited for is
    /// awaited by its task, which raises it to the priority of the caller, so quitting does
    /// not wait on background work while the Mac is busy.
    func drain() async {
        var inWork = state.withLock { $0.inWork }
        while let task = inWork {
            await task.value
            // A frame just captured is begun next when one waited as the piece ended.
            inWork = state.withLock { $0.isCapturedInWork ? $0.inWork : nil }
        }
    }

    /// What a piece of work was begun for.
    private enum Purpose: Sendable {
        case captured
        case raise(Int)
        case request(Int)
    }

    /// Begins the next piece of work by the rule, unless one is in work or nothing is to do.
    private func beginNext(_ state: inout State) {
        guard state.inWork == nil, let captured = state.captured, let waiting = state.waiting else { return }
        state.isCapturedInWork = !state.jobs.isEmpty
        // Who asked for the frames that wait waits behind every piece until none is left, so
        // each piece is done at least at the highest priority among them.
        // When the queue is late, that is at least utility priority.
        let asked = max(state.requests.map(\.priority).max() ?? .background, isLate(state) ? .utility : .background)
        if let job = state.jobs.popLast() {
            state.inWork = Task(priority: state.raise == nil ? asked : .userInitiated) { [self] in
                await captured(job)
                ended(.captured, outcome: .continuing)
            }
        } else if let raise = state.raise, raise.continuation != nil {
            state.inWork = Task(priority: .userInitiated) { [self] in
                let outcome = await waiting(Self.batchSize, raise.batch) { [self] in
                    self.state.withLock { !$0.jobs.isEmpty || $0.raise?.identifier != raise.identifier || $0.raise?.continuation == nil }
                }
                ended(.raise(raise.identifier), outcome: outcome)
            }
        } else if let request = state.requests.first {
            let deferred = isDeferring(state)
            state.inWork = Task(priority: asked) { [self] in
                // What the system asks to stop is not begun again, and has failed for now.
                var outcome = BatchOutcome.failed
                if !deferred, !request.shouldDefer() {
                    outcome = await waiting(Self.batchSize, request.batch) { [self] in
                        // A batch gives way to a frame just captured and to the raised frames.
                        self.state.withLock { state in
                            !state.jobs.isEmpty || state.raise?.continuation != nil || state.requests.first?.identifier != request.identifier
                        } || request.shouldDefer()
                    }
                    if outcome.continues, request.shouldDefer() { outcome = .failed }
                }
                ended(.request(request.identifier), outcome: outcome)
            }
        }
    }

    /// Notes that the piece of work begun last has ended, tells who waited for it, and begins the next.
    private func ended(_ purpose: Purpose, outcome: BatchOutcome) {
        let answer = state.withLock { state -> (CheckedContinuation<Bool, Never>?, Bool)? in
            state.inWork = nil
            defer { beginNext(&state) }
            // A search gets its immediate attempt, but a second consecutive model failure
            // ends its run too. It must not make one failing request for each stored frame.
            let result: BatchOutcome
            if case .skipped = outcome, isDeferring(state) { result = .failed } else { result = outcome }
            // The request may have been given up, or the raise ended, while the batch ran.
            switch purpose {
            case .captured:
                return nil
            case .raise(let identifier):
                guard state.raise?.identifier == identifier, let asker = state.raise?.continuation,
                      let done = state.raise?.batch.result(after: result) else { return nil }
                state.raise?.continuation = nil
                return (asker, done)
            case .request(let identifier):
                guard let index = state.requests.firstIndex(where: { $0.identifier == identifier }) else { return nil }
                // A raise or a sealed chunk may have come before this request while it was running.
                if case .interrupted = result, state.raise?.continuation != nil || index > 0 { return nil }
                if case .failed = result { state.leave(state.requests[index]) }
                guard let done = state.requests[index].batch.result(after: result) else { return nil }
                return (state.requests.remove(at: index).continuation, done)
            }
        }
        if let (asker, done) = answer { asker?.resume(returning: done) }
    }
}
