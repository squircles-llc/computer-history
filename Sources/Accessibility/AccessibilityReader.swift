import CoreGraphics
import Foundation
import OSLog
import Synchronization

/// Asks the accessibility process what the app needs to know of other apps, and keeps that
/// process running: it is started at the first question, and started again after its run
/// ended (`AccessibilityRun`).
///
/// A process that did not answer is not waited for again. From the end of a run, every
/// question gets no answer at once, until another run has answered a question of the
/// reader's own; that run is started not sooner than a time after the last end that doubles
/// with each run that fails, and never while an earlier start has not returned. So a
/// process that is silent, dead or cannot start costs what records the Mac one question's
/// time once, and then nothing.
///
/// The app itself never uses the Accessibility API to ask about other apps: a request can
/// be answered inside the asking process, by AppKit, on the asking thread. The code that
/// makes the requests is no part of the app; it is the tool `AccessibilityHelper` inside it.
/// Every question is answered within its time limit, counted from when it is asked, the
/// starting of the process included. Safe to call from any thread.
nonisolated final class AccessibilityReader: Sendable {
    /// How the accessibility process is started.
    struct Launch: Sendable {
        var start: @Sendable () throws -> AccessibilityRun.Started

        /// The tool inside the app; `nil` when the app does not hold it.
        static var real: Launch? {
            executable(in: Bundle.main).map { process($0, arguments: []) }
        }

        /// The name of the tool's file in the app.
        static let executableName = "AccessibilityHelper"

        /// The tool's file in an app, `nil` when the app does not hold it. It is in
        /// `Contents/Helpers`, not beside the app's executable: a process whose file is in
        /// `Contents/MacOS` has the app as its bundle, and when it checks in with Launch
        /// Services (the Accessibility client does, by itself)
        /// it is listed as a second running copy of the app, under the app's identifier and
        /// path. An Apple event to the app by its path or identifier then finds two
        /// processes. From `Contents/Helpers` it is listed as a background process of its own.
        static func executable(in bundle: Bundle) -> URL? {
            let url = bundle.bundleURL.appending(path: "Contents/Helpers/\(executableName)", directoryHint: .notDirectory)
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }

        /// An executable that takes the questions on its standard input and gives the
        /// answers on its standard output.
        static func process(_ executable: URL, arguments: [String]) -> Launch {
            Launch {
                var questions: [Int32] = [0, 0], answers: [Int32] = [0, 0]
                guard pipe(&questions) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                guard pipe(&answers) == 0 else {
                    questions.forEach { close($0) }
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                // The ends the app keeps are not passed on to any process it starts.
                _ = fcntl(questions[1], F_SETFD, FD_CLOEXEC)
                _ = fcntl(answers[0], F_SETFD, FD_CLOEXEC)
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                // Nothing of this process's environment is the other's: not what a test runner
                // or a debugger put there for this one.
                process.environment = [:]
                process.standardInput = FileHandle(fileDescriptor: questions[0], closeOnDealloc: false)
                process.standardOutput = FileHandle(fileDescriptor: answers[1], closeOnDealloc: false)
                process.standardError = FileHandle.nullDevice
                // The ends the process holds are closed here, so that its end is seen as the
                // end of its answers.
                defer {
                    close(questions[0])
                    close(answers[1])
                }
                do {
                    try process.run()
                } catch {
                    close(questions[1])
                    close(answers[0])
                    throw error
                }
                return AccessibilityRun.Started(name: String(process.processIdentifier), questions: questions[1], answers: answers[0]) {
                    // It keeps nothing that an orderly end would save, and may not be answering.
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }

    /// How long a question about one element or one window may take, the starting of the
    /// process included. The process itself gives up a single message to an app much sooner.
    static let limit = DispatchTimeInterval.seconds(2)
    /// The same for a question that reads a whole window, which has its own limit of time.
    static let readingLimit = DispatchTimeInterval.milliseconds(Int(WindowContent.maximumDuration * 1000) + 1500)
    /// The same for the notifications on screen, which the process reads within
    /// `NotificationBanner.readingLimit`: an image waits for the answer.
    static let notificationLimit = DispatchTimeInterval.milliseconds(Int(NotificationBanner.readingLimit * 1000) + 150)
    /// The least time from the end of a run to the start of the next, after one failure;
    /// it doubles with each further one, up to `longestStartInterval`.
    static let startInterval: TimeInterval = 1
    static let longestStartInterval: TimeInterval = 60

    private let launch: Launch?
    private let startInterval: TimeInterval
    private let clock: AccessibilityClock
    private let isAllowed: @Sendable () -> Bool
    private let state: Mutex<State>
    private let logger = Logger(subsystem: "Accessibility", category: "AccessibilityReader")

    private struct State {
        /// The run that is open, if one is.
        var run: AccessibilityRun?
        /// Whether the open run has still to answer the reader's own question: until it
        /// has, no other question is given to it.
        var isProving = false
        /// Whether the open run has given an answer: its process is up and reads its
        /// questions as they come.
        var hasAnswered = false
        /// Whether the open run is being asked the reader's own question because a
        /// question about the moment came before it had answered.
        var isProbed = false
        /// Whether a start of the process has not returned yet. No other is begun meanwhile.
        var isStarting = false
        /// Not before this is the next run started; `nil` while no run has ended.
        var nextStart: DispatchTime?
        /// The time from the end of the next run that fails to the start after it.
        var interval: TimeInterval
        var number: UInt64 = 0
    }

    /// What is done with one question.
    private enum Course {
        case none
        case ask(AccessibilityRun, UInt64)
        case prove(AccessibilityRun, UInt64)
        /// The question has no answer, and the run is asked the reader's own question,
        /// beside whatever else it is asked.
        case probe(AccessibilityRun, UInt64)
    }

    /// - Parameters:
    ///   - launch: How the process is started; `nil` when it cannot be.
    ///   - startInterval: The least time from the end of a run to the start of the next.
    ///   - clock: The time the reader and its runs go by.
    ///   - isAllowed: Whether the app may use the Accessibility API. While it may not,
    ///     nothing is asked and no process is started.
    init(
        launch: Launch?, startInterval: TimeInterval = AccessibilityReader.startInterval, clock: AccessibilityClock = .real,
        isAllowed: @escaping @Sendable () -> Bool
    ) {
        self.launch = launch
        self.startInterval = startInterval
        self.clock = clock
        self.isAllowed = isAllowed
        state = Mutex(State(interval: startInterval))
        if launch == nil { logger.fault("The app does not hold its accessibility process. Nothing of other apps is read.") }
    }

    /// The reader of the app: the tool inside it, asked while the system lets the app use
    /// the Accessibility API.
    static var real: AccessibilityReader {
        AccessibilityReader(launch: .real) { Permission.isAccessibilityAllowed }
    }

    deinit {
        state.withLock { $0.run }?.end()
    }

    // MARK: Questions

    /// What the system finds at a point of the screen. There is no answer also when
    /// nothing was found there or the request for it failed.
    /// - Parameter excluded: The processes of the apps that are not recorded. The
    ///   accessibility process reads nothing of an element of one of them.
    func element(at point: CGPoint, excluding excluded: [pid_t] = []) async -> Asked<Excludable<AccessibilityElement>> {
        await withCheckedContinuation { continuation in
            askElement(at: point, excluding: excluded) { continuation.resume(returning: $0) }
        }
    }

    /// The same, asked before this returns: the question's time counts from now. It does
    /// not wait; it can be called on the main thread. `answer` is called once, on any
    /// thread, and nothing that waits belongs in it: no other answer is read meanwhile.
    ///
    /// The answer tells what holds at the moment of the question, so the question is
    /// given only to a process that is known to answer (`isOfTheMoment`). It is complete:
    /// the accessibility process names the app of the element in the same reading.
    func askElement(
        at point: CGPoint, excluding excluded: [pid_t], answer: @escaping @Sendable (Asked<Excludable<AccessibilityElement>>) -> Void
    ) {
        ask(.element(x: point.x, y: point.y, excluded: excluded), within: Self.limit, isOfTheMoment: true) { found in
            switch found {
            case .element(let element): answer(.answered(.value(element)))
            case .excluded: answer(.answered(.excluded))
            default: answer(.unanswered)
            }
        }
    }

    /// The element that has the keyboard. There is no answer also when the accessibility
    /// process could not tell, because a request of its failed.
    /// - Parameter excluded: As for `element(at:excluding:)`.
    func focus(readsSelection: Bool, excluding excluded: [pid_t] = []) async -> Asked<Excludable<AccessibilityFocus?>> {
        await withCheckedContinuation { continuation in
            askFocus(readsSelection: readsSelection, excluding: excluded) { continuation.resume(returning: $0) }
        }
    }

    /// The same, asked before this returns, as `askElement(at:excluding:answer:)` is.
    func askFocus(
        readsSelection: Bool, excluding excluded: [pid_t], answer: @escaping @Sendable (Asked<Excludable<AccessibilityFocus?>>) -> Void
    ) {
        let asked = clock.now()
        ask(.focus(readsSelection: readsSelection, excluded: excluded), within: Self.limit, isOfTheMoment: true) { [clock, logger] found in
            let told = clock.now()
            switch found {
            case .focus(let focus): answer(.answered(.value(focus)))
            case .excluded: answer(.answered(.excluded))
            default: answer(.unanswered)
            }
            // The answer is given first: it has a time limit, which the log takes nothing of.
            if !readsSelection, let note = Self.note(onKeyboard: found, after: Double(told.uptimeNanoseconds - asked.uptimeNanoseconds) / 1e9) {
                logger.notice("\(note, privacy: .public)")
            }
        }
    }

    /// From this time on the log says how long the answer about a key took.
    static let slowKeyAnswer: TimeInterval = 0.1

    /// What the log says of the answer about a key: why nothing told who had the keyboard,
    /// and how long an answer took that was slow. It names no app. A question that was not
    /// given to the accessibility process ends at once; one that it did not answer ends later.
    /// - Returns: `nil` for an answer that came soon.
    static func note(onKeyboard answer: AccessibilityAnswer?, after time: TimeInterval) -> String? {
        let isSlow = time >= slowKeyAnswer
        let time = "after \(Int((time * 1000).rounded())) ms"
        switch answer {
        case .focus(let focus?) where focus.application == .unknown:
            return "Who has the keyboard is not known: the app of the element could not be read, \(time)."
        case .focus, .excluded:
            return isSlow ? "The answer about who has the keyboard came \(time)." : nil
        case .focusUnknown(failed: .element, let error):
            return "Who has the keyboard is not known: the request for the element failed with error \(error), \(time)."
        case .focusUnknown(failed: .subrole, let error):
            return "Who has the keyboard is not known: the request whether it is a password field failed with error \(error), \(time)."
        default:
            return "Who has the keyboard is not known: the accessibility process was not asked or gave no answer, \(time)."
        }
    }

    /// The focused window of a process, and the page it shows.
    func focusedWindow(of process: pid_t) async -> Asked<AccessibilityWindow?> {
        guard case .focusedWindow(let window) = await answer(to: .focusedWindow(process: process), within: Self.limit) else { return .unanswered }
        return .answered(window)
    }

    /// The text of the focused window of a process.
    func windowContent(of process: pid_t, asksForTree: Bool) async -> Asked<(content: WindowContent?, tree: TreeRequest?)> {
        let question = AccessibilityQuestion.windowContent(process: process, asksForTree: asksForTree)
        guard case .windowContent(let content, let tree) = await answer(to: question, within: Self.readingLimit) else { return .unanswered }
        return .answered((content, tree))
    }

    /// The file and the web page that the focused window of a process shows.
    /// - Parameter observation: The number of the uninterrupted observation the answer is for.
    func windowDocument(of process: pid_t, observation: Int) async -> Asked<(url: String?, document: String?)> {
        guard case .windowDocument(let url, let document) = await answer(to: .windowDocument(process: process, observation: observation), within: Self.limit) else {
            return .unanswered
        }
        return .answered((url, document))
    }

    /// The notifications a process shows; `nil` when they cannot be read in full. Waits for
    /// the answer, so it is not for the main thread.
    func notifications(of process: pid_t) -> [NotificationBanner]? {
        let found = Mutex<AccessibilityAnswer?>(nil)
        let done = DispatchSemaphore(value: 0)
        ask(.notifications(process: process), within: Self.notificationLimit) { answer in
            found.withLock { $0 = answer }
            done.signal()
        }
        // The question's own limit answers it in time; this wait has one of its own all the same.
        guard clock.waits(done, clock.now() + Self.notificationLimit + .milliseconds(100)),
              case .notifications(let banners) = found.withLock({ $0 }) else { return nil }
        return banners
    }

    /// Presses the button of a process's windows whose name is `button` or begins with it;
    /// `false` when it was not pressed, for any reason.
    func press(button: String, of process: pid_t) async -> Bool {
        await answer(to: .press(process: process, button: button), within: Self.limit) == .pressed(true)
    }

    /// Whether the accessibility process runs and may use the Accessibility API.
    func isPermitted() async -> Bool {
        await answer(to: .permission, within: Self.limit) == .permitted
    }

    // MARK: The process

    private func answer(to question: AccessibilityQuestion, within limit: DispatchTimeInterval) async -> AccessibilityAnswer? {
        await withCheckedContinuation { continuation in
            ask(question, within: limit) { continuation.resume(returning: $0) }
        }
    }

    /// Asks one question. `answer` is called once, on any thread, with `nil` when nothing is known.
    /// - Parameter isOfTheMoment: Whether the answer must tell what holds at the moment of
    ///   the question: who has the keyboard, what is at a place. Such a question is not
    ///   left to wait for a process that is still starting, which would answer it, and
    ///   the ones that waited with it, from one reading made when it is up: another app
    ///   may have the keyboard by then. It has no answer until the process has answered
    ///   once, and the process is given the reader's own question in its place. Every
    ///   other question is given to the process meanwhile, as if no such one had come.
    private func ask(
        _ question: AccessibilityQuestion, within limit: DispatchTimeInterval, isOfTheMoment: Bool = false,
        answer: @escaping @Sendable (AccessibilityAnswer?) -> Void
    ) {
        let deadline = clock.now() + limit
        guard isAllowed() else { return answer(nil) }
        switch course(isOfTheMoment: isOfTheMoment) {
        case .none:
            answer(nil)
        case .ask(let run, let number):
            give(question, number: number, to: run, before: deadline, answer: answer)
        case .probe(let run, let number):
            answer(nil)
            give(.permission, number: number, to: run, before: deadline) { [weak self, weak run] _ in
                self?.state.withLock { state in
                    if let run, state.run === run { state.isProbed = false }
                }
            }
        case .prove(let run, let number):
            // The question that began the run does not wait for it.
            answer(nil)
            prove(run, number: number)
        }
    }

    /// Gives a question to a run.
    private func give(
        _ question: AccessibilityQuestion, number: UInt64, to run: AccessibilityRun, before deadline: DispatchTime,
        answer: @escaping @Sendable (AccessibilityAnswer?) -> Void
    ) {
        run.ask(AccessibilityChannel.Request(number: number, question: question), before: deadline) { [weak self, weak run, logger] outcome in
            switch outcome {
            case .answer(let found):
                // The process works: the next one that fails is started again soon.
                if let self {
                    state.withLock { state in
                        state.interval = self.startInterval
                        if let run, state.run === run { state.hasAnswered = true }
                    }
                }
                return answer(found)
            case .busy: logger.error("The accessibility process took no more questions of this kind.")
            case .tooLong: logger.error("An answer of the accessibility process was longer than a message may be.")
            case .refused, nil: break
            }
            answer(nil)
        }
    }

    /// Asks a run the reader's own question. The run is given no other until it has
    /// answered, and is ended when it does not.
    private func prove(_ run: AccessibilityRun, number: UInt64) {
        run.ask(AccessibilityChannel.Request(number: number, question: .permission), before: clock.now() + Self.limit) { [weak self, weak run] outcome in
            // Any answer shows that the process takes questions and gives answers.
            guard outcome != nil else {
                run?.end()
                return
            }
            self?.state.withLock { state in
                guard let run, state.run === run else { return }
                state.isProving = false
                state.hasAnswered = true
            }
        }
    }

    /// A question's time was over while the process of `run` had not had the time to
    /// answer. Nothing more waits for that process: the next questions have no answer at
    /// once, until it has answered the reader.
    private func runOutlived(_ run: AccessibilityRun) {
        let number = state.withLock { state -> UInt64? in
            guard state.run === run, !state.isProving else { return nil }
            state.isProving = true
            state.number += 1
            return state.number
        }
        if let number { prove(run, number: number) }
    }

    /// Decides what is done with a question, and starts a run when one is due.
    private func course(isOfTheMoment: Bool) -> Course {
        state.withLock { state in
            state.number += 1
            if let run = state.run {
                guard !state.isProving else { return .none }
                // A question of the moment is not given to a run that has not answered
                // yet. Nothing else is held back for that.
                guard isOfTheMoment, !state.hasAnswered else { return .ask(run, state.number) }
                guard !state.isProbed else { return .none }
                state.isProbed = true
                return .probe(run, state.number)
            }
            guard let launch, !state.isStarting, state.nextStart.map({ $0 <= clock.now() }) ?? true else { return .none }
            state.isStarting = true
            // Making the run does not wait for the process. The run is told of its end under
            // this lock at the soonest, so it is the open run by then.
            let run = AccessibilityRun(
                start: launch.start,
                returned: { [weak self] in self?.state.withLock { $0.isStarting = false } },
                first: { [weak self] in self?.note($0, ofProcess: $1) },
                outlived: { [weak self] in self?.runOutlived($0) },
                ended: { [weak self] in self?.runEnded($0) },
                clock: clock
            )
            state.run = run
            state.hasAnswered = false
            // The first run of all is given the question that began it, unless that is a
            // question of the moment. A run after one that ended has to answer the reader
            // before it is given any.
            state.isProving = state.nextStart != nil
            state.isProbed = !state.isProving && isOfTheMoment
            if state.isProving { return .prove(run, state.number) }
            return state.isProbed ? .probe(run, state.number) : .ask(run, state.number)
        }
    }

    private func runEnded(_ run: AccessibilityRun) {
        state.withLock { state in
            guard state.run === run else { return }
            state.run = nil
            state.isProving = false
            state.hasAnswered = false
            state.isProbed = false
            state.nextStart = clock.now() + state.interval
            state.interval = min(state.interval * 2, Self.longestStartInterval)
        }
    }

    /// Says in the log, once for each run of the process, whether it may ask other apps. The
    /// system decides that by the app that started the process; a process that may not,
    /// while the app may, reads nothing, and the log is where that shows.
    private func note(_ outcome: AccessibilityOutcome, ofProcess process: String) {
        if outcome == .refused {
            guard isAllowed() else { return }
            logger.fault("The accessibility process \(process, privacy: .public) may not use the Accessibility API, though the app may. Nothing of other apps is read.")
        } else {
            logger.notice("The accessibility process \(process, privacy: .public) may use the Accessibility API.")
        }
    }
}
