import Synchronization

/// The order in which a background indexer works on frames: one at a time, frames just
/// captured first, and the frames that wait in the library in between.
///
/// A frame just captured is live work: search needs it soon, and it is done at utility
/// priority. While `maximumCapturedCount` captured frames wait, a newly captured one is
/// skipped: it stays waiting in the library. The frames that wait in the library are
/// catch-up: frames that were skipped or failed, and every frame when new models or new code
/// make what is stored again. When asked, they are done a batch at a time, newest first,
/// until none is left, at background priority, where the system runs work only when nothing
/// else wants the processor and on its efficiency cores. Each batch goes behind the frames
/// just captured, and stops as soon as one of those waits; that frame waits for the one frame
/// the batch has in work, which is raised to its priority meanwhile. When to ask is the
/// system's to decide (`WaitingWork`), so this has no timer of its own. Work that is given up
/// is stopped, also the frame in work: frames that are not done stay waiting in the library.
nonisolated final class FrameWorkQueue<Job: Sendable>: Sendable {
    /// What became of a batch of the frames that wait in the library.
    enum BatchOutcome: Sendable {
        /// Frames were done, or the batch stopped early: more may wait.
        case continuing
        /// No frame waits.
        case finished
        /// The work failed for a reason that is not the frame's, such as a busy Neural
        /// Engine, failing models or the library: it would fail for the next frame too.
        case failed
    }

    /// Does a frame just captured.
    typealias CapturedWork = @Sendable (Job) async -> Void
    /// Does up to `limit` of the frames that wait in the library, newest first, and stops
    /// before the next frame once `shouldStop` returns `true`.
    typealias WaitingWork = @Sendable (_ limit: Int, _ shouldStop: @escaping @Sendable () -> Bool) async -> BatchOutcome

    /// A request to do the frames that wait in the library.
    private struct Request: Sendable {
        let round: Int
        let shouldDefer: @Sendable () -> Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private enum Command: Sendable {
        case captured(Job, round: Int)
        case waiting(Request)
        case batchEnded(Request, BatchOutcome)
        case drain(CheckedContinuation<Void, Never>)
    }

    /// How many of the frames that wait in the library are looked up at a time.
    private static var batchSize: Int { 60 }

    private let maximumCapturedCount: Int
    private let stream: AsyncStream<Command>
    private let commands: AsyncStream<Command>.Continuation
    private let capturedCount = Atomic<Int>(0)
    /// Raised when the work is given up: work asked for in an earlier round is not begun.
    /// Changed only together with `inWork`.
    private let round = Atomic<Int>(0)
    /// Cancels the work being done; called when the work is given up.
    private let inWork = Mutex<(@Sendable () -> Void)?>(nil)

    init(maximumCapturedCount: Int) {
        self.maximumCapturedCount = maximumCapturedCount
        (stream, commands) = AsyncStream.makeStream(of: Command.self)
    }

    /// Starts the work. Called once, by the indexer that owns the queue.
    func start(captured: @escaping CapturedWork, waiting: @escaping WaitingWork) {
        Task(priority: .utility) { [weak self, stream] in
            // The batch in work, and the requests that came while it was. Only this task touches them.
            var batch: Task<Void, Never>?
            var held: [Request] = []
            for await command in stream {
                guard let self else { continue }
                switch command {
                case .captured(let job, let round):
                    // The batch stops before its next frame. Waiting for it raises the frame it has in work to this priority.
                    await batch?.value
                    await self.work(of: round, priority: .utility) { await captured(job) }?.value
                    self.capturedCount.subtract(1, ordering: .relaxed)
                case .waiting(let request):
                    guard batch == nil else {
                        held.append(request)
                        continue
                    }
                    guard request.round == self.round.load(ordering: .relaxed), !request.shouldDefer() else {
                        request.continuation.resume(returning: false)
                        continue
                    }
                    // Frames just captured come first: the batch goes behind them.
                    guard self.capturedCount.load(ordering: .relaxed) == 0 else {
                        self.commands.yield(command)
                        continue
                    }
                    batch = self.work(of: request.round, priority: .background) { [self] in
                        let outcome = await waiting(Self.batchSize) { [self] in
                            capturedCount.load(ordering: .relaxed) > 0 || request.round != round.load(ordering: .relaxed) || request.shouldDefer()
                        }
                        commands.yield(.batchEnded(request, outcome))
                    }
                    // Given up since the round was looked at.
                    if batch == nil { request.continuation.resume(returning: false) }
                case .batchEnded(let request, let outcome):
                    batch = nil
                    switch outcome {
                    case .continuing: self.commands.yield(.waiting(request))
                    case .finished: request.continuation.resume(returning: true)
                    case .failed: request.continuation.resume(returning: false)
                    }
                    for request in held { self.commands.yield(.waiting(request)) }
                    held = []
                case .drain(let continuation):
                    await batch?.value
                    continuation.resume()
                }
            }
        }
    }

    /// Adds a frame just captured, unless too many wait already.
    func enqueue(_ job: Job) {
        guard capturedCount.load(ordering: .relaxed) < maximumCapturedCount else { return }
        capturedCount.add(1, ordering: .relaxed)
        commands.yield(.captured(job, round: round.load(ordering: .relaxed)))
    }

    /// Does the frames that wait in the library, between frames just captured, until none
    /// is left. Returns `false` when it stopped before that: the work failed, `shouldDefer`
    /// returned `true`, or the work was given up.
    func doWaitingFrames(shouldDefer: @escaping @Sendable () -> Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            commands.yield(.waiting(Request(round: round.load(ordering: .relaxed), shouldDefer: shouldDefer, continuation: continuation)))
        }
    }

    /// Gives up the work that waits, and cancels the frame in work. The frames stay waiting
    /// in the library. Frames enqueued from here on are done as before.
    func giveUp() {
        inWork.withLock { cancel in
            round.add(1, ordering: .relaxed)
            cancel?()
        }
    }

    /// Returns once every command given so far has been carried out, or given up.
    func drain() async {
        await withCheckedContinuation { commands.yield(.drain($0)) }
    }

    /// Begins `body` unless the work of `round` was given up, in a task that giving up cancels.
    /// Returns `nil` when it was not begun. One piece of work is begun at a time.
    private func work(of round: Int, priority: TaskPriority, _ body: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        inWork.withLock { cancel in
            guard round == self.round.load(ordering: .relaxed) else { return nil }
            let task = Task(priority: priority) { [self] in
                await body()
                inWork.withLock { $0 = nil }
            }
            cancel = { task.cancel() }
            return task
        }
    }
}
