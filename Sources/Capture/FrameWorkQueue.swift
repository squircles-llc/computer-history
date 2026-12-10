import Synchronization

/// The order in which a background indexer works on frames: one at a time, frames just
/// captured first, and the frames that wait in the library in between.
///
/// While `maximumCapturedCount` captured frames wait, a newly captured one is skipped: it
/// stays waiting in the library. When asked, the frames that wait in the library are done
/// a batch at a time, newest first, until none is left; each batch goes behind the frames
/// just captured, and stops as soon as one of those waits. When to ask is the system's to
/// decide (`WaitingFrameWork`), so this has no timer of its own. Work that is given up is
/// stopped, also the frame in work: frames that are not done stay waiting in the library.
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

    private enum Command: Sendable {
        case captured(Job, round: Int)
        case waiting(round: Int, shouldDefer: @Sendable () -> Bool, CheckedContinuation<Bool, Never>)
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
            for await command in stream {
                await self?.perform(command, captured: captured, waiting: waiting)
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
            commands.yield(.waiting(round: round.load(ordering: .relaxed), shouldDefer: shouldDefer, continuation))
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

    private func perform(_ command: Command, captured: @escaping CapturedWork, waiting: @escaping WaitingWork) async {
        switch command {
        case .captured(let job, let round):
            defer { capturedCount.subtract(1, ordering: .relaxed) }
            await work(of: round) { await captured(job) }
        case .waiting(let round, let shouldDefer, let continuation):
            guard round == self.round.load(ordering: .relaxed), !shouldDefer() else {
                continuation.resume(returning: false)
                return
            }
            // Frames just captured come first: the batch goes behind them.
            guard capturedCount.load(ordering: .relaxed) == 0 else {
                commands.yield(command)
                return
            }
            let outcome = await work(of: round) {
                await waiting(Self.batchSize) { [self] in
                    capturedCount.load(ordering: .relaxed) > 0 || round != self.round.load(ordering: .relaxed) || shouldDefer()
                }
            } ?? .continuing
            switch outcome {
            case .continuing: commands.yield(command)
            case .finished: continuation.resume(returning: true)
            case .failed: continuation.resume(returning: false)
            }
        case .drain(let continuation):
            continuation.resume()
        }
    }

    /// Does `body` unless the work of `round` was given up, in a task that giving up cancels.
    /// Returns `nil` when it was not begun.
    private func work<Value: Sendable>(of round: Int, _ body: @escaping @Sendable () async -> Value) async -> Value? {
        let task = inWork.withLock { cancel -> Task<Value, Never>? in
            guard round == self.round.load(ordering: .relaxed) else { return nil }
            let task = Task<Value, Never>(priority: .utility) { await body() }
            cancel = { task.cancel() }
            return task
        }
        guard let task else { return nil }
        let value = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        inWork.withLock { $0 = nil }
        return value
    }
}
