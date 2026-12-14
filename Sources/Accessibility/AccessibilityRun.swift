import Foundation
import OSLog
import Synchronization

/// One run of the accessibility process, from before its start to after its end. It alone
/// holds the run's state and the pipes to and from the process: whether the run is open,
/// the questions that wait for an answer, and the two descriptors, each of which one thread
/// uses and closes.
///
/// The start of the process and every write to it happen in order on the run's own queue,
/// never under a lock, and each question has its time limit from the moment it is asked: a
/// process that does not read or does not answer ends the run when the first question's
/// time is over, and one that does not start ends it after `startLimit`; every question of
/// the run is then answered with nothing. A question whose time is over while the process
/// is starting, or has only just started, has no answer and ends nothing; the run tells
/// its maker (`outlived`), who gives it no other question until it has answered one. A run
/// that ended stays ended.
///
/// The run keeps nothing that keeps the run: what it calls is given the run, and holds it
/// only for the call.
///
/// Every deadline and every timer goes by one clock (`AccessibilityClock`), in the app the
/// one of `DispatchTime`, which stands still while the Mac sleeps: a sleep ends no run, and
/// no time is over on one clock and not on another.
nonisolated final class AccessibilityRun: Sendable {
    /// A started process, with the ends of the pipes that the app holds. The run closes them.
    struct Started: Sendable {
        /// What the log calls the process: its number.
        var name: String
        /// Where the questions are written.
        var questions: Int32
        /// Where the answers are read.
        var answers: Int32
        /// Ends the process at once if it still runs.
        var end: @Sendable () -> Void
    }

    typealias Handler = @Sendable (AccessibilityOutcome?) -> Void

    /// As many questions wait for an answer at a time; one more is answered with nothing at
    /// once. Every key and press that waits to be recorded has a question of its own
    /// (`InputEventRecorder.maximumWaitingCount`); the rest is for what else is read.
    static let maximumWaiting = InputEventRecorder.maximumWaitingCount + 64
    /// How long the process may take to start. A question whose own time is over sooner is
    /// answered with nothing and leaves the run to its start.
    static let startLimit = DispatchTimeInterval.seconds(2)
    /// A process that has run for as long before a question's time is over has had the
    /// time to answer it. It is more than the process gives its longest short reading.
    static let answerTime = DispatchTimeInterval.milliseconds(300)

    private struct State {
        var isOpen = true
        var started: Started?
        /// When the process was started.
        var startTime: DispatchTime?
        /// Each question that waits, with the time after which no answer to it counts.
        var waiting: [UInt64: (deadline: DispatchTime, answer: Handler)] = [:]
    }

    private let state = Mutex(State())
    /// The start of the process, each write to it and the closing of its pipe, in order.
    private let queue = DispatchQueue(label: "AccessibilityRun", qos: .userInitiated)
    private let logger = Logger(subsystem: "Accessibility", category: "AccessibilityRun")
    private let clock: AccessibilityClock
    private let startDeadline: DispatchTime
    private let outlived: @Sendable (AccessibilityRun) -> Void
    private let ended: @Sendable (AccessibilityRun) -> Void

    /// - Parameters:
    ///   - start: Starts the process. It may take long or never return; the run does not wait for it.
    ///   - returned: Called when `start` has returned, with a process or without.
    ///   - first: Called with the outcome of the first question that is answered.
    ///   - outlived: Called with the run when a question's time is over and the run goes
    ///     on, because the process had not had the time to answer.
    ///   - ended: Called once, with the run, when it has ended.
    ///   - clock: The time the run goes by.
    init(
        start: @escaping @Sendable () throws -> Started, returned: @escaping @Sendable () -> Void = {},
        first: @escaping @Sendable (AccessibilityOutcome, _ process: String) -> Void,
        outlived: @escaping @Sendable (AccessibilityRun) -> Void = { _ in }, ended: @escaping @Sendable (AccessibilityRun) -> Void = { _ in },
        clock: AccessibilityClock = .real
    ) {
        self.clock = clock
        startDeadline = clock.now() + Self.startLimit
        self.outlived = outlived
        self.ended = ended
        clock.after(startDeadline) { [weak self] in
            guard let self, state.withLock({ $0.isOpen && $0.started == nil }) else { return }
            logger.fault("The accessibility process did not start in time.")
            end()
        }
        queue.async { [self] in
            let started: Started
            do {
                defer { returned() }
                started = try start()
            } catch {
                logger.fault("The accessibility process could not be started: \(error.localizedDescription, privacy: .public)")
                return end()
            }
            // Writing to a process that is gone ends the write, not this app by a signal, and
            // a process that does not read makes the write give up, not wait.
            let flags = fcntl(started.questions, F_GETFL)
            let isSet = fcntl(started.questions, F_SETNOSIGPIPE, 1) != -1 && flags != -1 && fcntl(started.questions, F_SETFL, flags | O_NONBLOCK) != -1
            if !isSet {
                logger.fault("The pipe to the accessibility process could not be set up: error \(errno, privacy: .public).")
                end()
            }
            let isOpen = state.withLock { state in
                if state.isOpen {
                    state.started = started
                    state.startTime = clock.now()
                }
                return state.isOpen
            }
            if !isOpen {
                // The run ended while the process was starting.
                started.end()
                close(started.questions)
            }
            // What asks waits for the answers at this quality of service.
            let reading = Thread { [weak self, clock] in
                var isFirst = true
                while let reply = AccessibilityChannel.read(AccessibilityChannel.Reply.self, from: started.answers) {
                    guard let self else { break }
                    if isFirst { first(reply.outcome, started.name) }
                    isFirst = false
                    guard let waiting = self.take(reply.number) else { continue }
                    // An answer that comes after its question's time is no answer, and the
                    // run that gave it has ended, whether or not its timer came first.
                    if waiting.deadline < clock.now() {
                        self.logger.error("The accessibility process answered too late and is ended.")
                        self.end()
                        waiting.answer(nil)
                    } else {
                        waiting.answer(reply.outcome)
                    }
                }
                self?.end()
                close(started.answers)
            }
            reading.name = "AccessibilityRun"
            reading.qualityOfService = .userInitiated
            reading.start()
        }
    }

    var isOpen: Bool {
        state.withLock { $0.isOpen }
    }

    /// Asks one question. `answer` is called once, on any thread, before `deadline` or
    /// shortly after it: with `nil` when the run has ended or ends before the answer.
    func ask(_ request: AccessibilityChannel.Request, before deadline: DispatchTime, answer: @escaping Handler) {
        let isTaken = state.withLock { state in
            guard state.isOpen, state.waiting.count < Self.maximumWaiting else { return false }
            state.waiting[request.number] = (deadline, answer)
            return true
        }
        guard isTaken else { return answer(nil) }
        clock.after(deadline) { [weak self] in
            guard let self, let late = take(request.number) else { return }
            // The process has its own time to start, and one that had started only just
            // before the question's time was over did not have the time to answer it: such
            // a question has no answer, and the run goes on.
            let hadItsTime = state.withLock { state in
                state.startTime.map { $0 + Self.answerTime <= late.deadline } ?? (clock.now() >= startDeadline)
            }
            if hadItsTime {
                logger.error("The accessibility process did not answer in time and is ended.")
                // The run is ended first, so that the question asked next is not given to it.
                end()
            } else {
                // Its maker is told first, for the same reason.
                outlived(self)
            }
            late.answer(nil)
        }
        queue.async { [self] in
            // A question whose time is over, or whose run has ended, is not written.
            let descriptor = state.withLock { $0.waiting[request.number] == nil ? nil : $0.started?.questions }
            guard let descriptor else { return }
            if AccessibilityChannel.write(request, to: descriptor, before: deadline, now: clock.now) != .sent { end() }
        }
    }

    /// Ends the run: ends the process and answers what still waits with nothing. The first
    /// call does it; the others do nothing.
    func end() {
        let (isEnding, started, waiting) = state.withLock { state -> (Bool, Started?, [Handler]) in
            guard state.isOpen else { return (false, nil, []) }
            state.isOpen = false
            defer {
                state.started = nil
                state.waiting = [:]
            }
            return (true, state.started, state.waiting.values.map(\.answer))
        }
        guard isEnding else { return }
        if let started {
            started.end()
            // After the write that may be under way: no write meets a closed descriptor.
            queue.async { close(started.questions) }
        }
        ended(self)
        waiting.forEach { $0(nil) }
    }

    private func take(_ number: UInt64) -> (deadline: DispatchTime, answer: Handler)? {
        state.withLock { $0.waiting.removeValue(forKey: number) }
    }
}
