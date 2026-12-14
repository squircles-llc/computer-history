import Foundation
import Synchronization
import Testing

/// How the accessibility process takes questions and gives answers, over pipes of the test's
/// own: no request is made of any app.
struct AccessibilityServiceTests {
    /// A service that answers on pipes, on a thread of its own.
    private final class Service: Sendable {
        let questions: Int32
        let answers: Int32
        /// Where the service writes its answers. The thread closes it when the service
        /// returns, unless the test keeps it for an answer that is still worked on.
        let output: Int32
        let returned = DispatchSemaphore(value: 0)

        init(keepsOutput: Bool = false, limits: AccessibilityService.Limits = .init(), isAllowed: @escaping @Sendable () -> Bool = { true }, answer: @escaping @Sendable (AccessibilityQuestion) -> AccessibilityAnswer) {
            var toService: [Int32] = [0, 0], fromService: [Int32] = [0, 0]
            precondition(pipe(&toService) == 0 && pipe(&fromService) == 0)
            questions = toService[1]
            answers = fromService[0]
            output = fromService[1]
            let (input, output, done) = (toService[0], fromService[1], returned)
            startThread {
                AccessibilityService.serve(input: input, output: output, limits: limits, isAllowed: isAllowed, answer: answer)
                close(input)
                if !keepsOutput { close(output) }
                done.signal()
            }
        }

        func ask(_ number: UInt64, _ question: AccessibilityQuestion) {
            #expect(AccessibilityChannel.write(AccessibilityChannel.Request(number: number, question: question), to: questions) == .sent)
        }

        func reply() -> AccessibilityChannel.Reply? {
            AccessibilityChannel.read(AccessibilityChannel.Reply.self, from: answers)
        }
    }

    @Test(.timeLimit(.minutes(1))) func eachQuestionHasItsAnswerByItsNumber() {
        let service = Service { question in
            if case .focusedWindow(let process) = question { return .focusedWindow(UInt(process)) }
            return .permitted
        }
        service.ask(5, .focusedWindow(process: 50))
        service.ask(6, .permission)
        let replies = [service.reply(), service.reply()].compactMap { $0 }.sorted { $0.number < $1.number }
        #expect(replies.map(\.number) == [5, 6])
        #expect(replies.map(\.outcome) == [.answer(.focusedWindow(50)), .answer(.permitted)])
        close(service.questions)
        #expect(service.returned.wait(timeout: .now() + 10) == .success)
        close(service.answers)
    }

    /// While the system does not trust the process, it asks nothing and says so.
    @Test(.timeLimit(.minutes(1))) func nothingIsAskedWhileTheProcessIsNotTrusted() {
        let asked = Atomic(0)
        let service = Service(isAllowed: { false }) { _ in
            asked.add(1, ordering: .relaxed)
            return .permitted
        }
        service.ask(1, .focus(readsSelection: true))
        #expect(service.reply()?.outcome == .refused)
        #expect(asked.load(ordering: .relaxed) == 0)
        close(service.questions)
        close(service.answers)
    }

    /// The process works on a set number of questions at a time, and on the long ones apart
    /// from the short: one more is answered at once as not taken, and a question about the
    /// keyboard is answered while every place for the reading of a window is held.
    @Test(.timeLimit(.minutes(1))) func aQuestionBeyondWhatIsWorkedOnIsNotTaken() {
        let release = Gate()
        let service = Service(limits: .init(long: 2, short: 1)) { question in
            if question.isLong { release.wait() }
            return question.isLong ? .windowDocument(url: nil, document: nil) : .permitted
        }
        service.ask(1, .windowDocument(process: 10, observation: 0))
        service.ask(2, .windowContent(process: 10, asksForTree: false))
        service.ask(3, .windowDocument(process: 11, observation: 0))
        let third = service.reply()
        #expect(third?.number == 3 && third?.outcome == .busy)
        // The notifications, which an image waits for, are among the short questions.
        service.ask(4, .notifications(process: 10))
        let short = service.reply()
        #expect(short?.number == 4 && short?.outcome == .answer(.permitted))
        release.open()
        release.open()
        #expect(Set([service.reply(), service.reply()].compactMap { $0?.number }) == [1, 2])
        // A place that was given back is taken again.
        release.open()
        service.ask(5, .windowDocument(process: 10, observation: 0))
        #expect(service.reply()?.number == 5)
        close(service.questions)
        close(service.answers)
    }

    /// The end of the questions ends the service at once, also while an app keeps one of
    /// its answers waiting: the app that asked is gone, and nobody reads the answer.
    @Test(.timeLimit(.minutes(1))) func theServiceEndsWithTheQuestionsWhileAnAnswerWaits() {
        let release = Gate()
        let began = DispatchSemaphore(value: 0)
        let service = Service(keepsOutput: true) { _ in
            began.signal()
            release.wait()
            return .permitted
        }
        service.ask(1, .focus(readsSelection: false))
        began.wait()
        close(service.questions)
        #expect(service.returned.wait(timeout: .now() + 10) == .success)
        // The answer that waited is written after the service returned. Where it is written
        // stays open until it is, so its number names nothing else meanwhile.
        release.open()
        #expect(service.reply()?.number == 1)
        close(service.output)
        close(service.answers)
    }

    /// An answer that is longer than a message may be is told as that, to its own question;
    /// the questions after it are answered as before.
    @Test(.timeLimit(.minutes(1))) func anAnswerThatIsTooLongIsToldAsThat() {
        let service = Service { question in
            guard case .windowContent = question else { return .permitted }
            let line = String(repeating: "a", count: 1 << 20)
            // Each line is another: a property list holds a text that repeats only once.
            return .windowContent(WindowContent(lines: (0..<17).map { "\($0)" + line }, elementCount: 17, isTruncated: false), tree: nil)
        }
        service.ask(1, .windowContent(process: 10, asksForTree: false))
        let long = service.reply()
        #expect(long?.number == 1 && long?.outcome == .tooLong)
        service.ask(2, .permission)
        #expect(service.reply()?.outcome == .answer(.permitted))
        close(service.questions)
        close(service.answers)
    }
}

/// Starts a thread at the quality of service of the tests that wait for it.
private func startThread(_ work: @escaping @Sendable () -> Void) {
    let thread = Thread(block: work)
    thread.qualityOfService = .userInitiated
    thread.start()
}

/// Holds an answer of the test's service until the test lets it go. It is a pipe, because
/// the system reports a thread of the service that waits for a semaphore of the test's.
private final class Gate: Sendable {
    private let ends: (read: Int32, write: Int32)

    init() {
        var ends: [Int32] = [0, 0]
        precondition(pipe(&ends) == 0)
        self.ends = (ends[0], ends[1])
    }

    deinit {
        close(ends.read)
        close(ends.write)
    }

    /// Returns when `open()` was called once more than `wait()` has returned.
    func wait() {
        var byte: UInt8 = 0
        while read(ends.read, &byte, 1) < 0, errno == EINTR {}
    }

    func open() {
        var byte: UInt8 = 1
        while write(ends.write, &byte, 1) < 0, errno == EINTR {}
    }
}
