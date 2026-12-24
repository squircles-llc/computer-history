import AppKit
import Foundation
import Synchronization
import Testing
@testable import App

/// The app's side of its accessibility process, with a process of the test's own that gives
/// generated answers: no request is made of any app.
@Suite(.timeLimit(.minutes(1)), .endsInTime) struct AccessibilityReaderTests {
    /// A process that runs in this one: a thread that reads the questions and writes what
    /// the test answers. The questions come over a pipe as the real process has it. The
    /// answers go over a socket, which lets this side see when the app's side closed its end.
    private final class Service: Sendable {
        let starts = Mutex(0)
        let ends = Mutex(0)
        /// The starts of which the app closed both of its ends.
        let closed = Mutex(0)
        /// For each start whose thread has not ended, by its number, how far it has come.
        private let stages = Mutex<[Int: String]>([:])

        /// Waits until the process was started and the app closed both of its ends of every start.
        func waitUntilClosed(sourceLocation: SourceLocation = #_sourceLocation) async throws {
            do {
                try await wait(until: "the app has closed both pipes of each process it started") {
                    starts.withLock { $0 } > 0 && closed.withLock { $0 } == starts.withLock { $0 }
                }
            } catch {
                let stages = stages.withLock { $0 }.sorted { $0.key < $1.key }.map { "start \($0.key) \($0.value)" }
                Issue.record("When the wait ended: \(stages.joined(separator: "; "))", sourceLocation: sourceLocation)
                throw error
            }
        }
        let questions = Mutex<[AccessibilityQuestion]>([])
        /// What the process answers; `nil` answers nothing.
        let outcome: @Sendable (AccessibilityQuestion) -> AccessibilityOutcome?
        /// The process closes its pipes after this many questions.
        let questionsUntilEnd: Int?

        init(questionsUntilEnd: Int? = nil, outcome: @escaping @Sendable (AccessibilityQuestion) -> AccessibilityOutcome?) {
            self.outcome = outcome
            self.questionsUntilEnd = questionsUntilEnd
        }

        convenience init(answer: @escaping @Sendable (AccessibilityQuestion) -> AccessibilityAnswer) {
            self.init { .answer(answer($0)) }
        }

        var launch: AccessibilityReader.Launch {
            AccessibilityReader.Launch { [self] in
                let number = starts.withLock { $0 += 1; return $0 }
                var toService: [Int32] = [0, 0], fromService: [Int32] = [0, 0]
                precondition(pipe(&toService) == 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, &fromService) == 0)
                let comes: @Sendable (String) -> Void = { [self] stage in stages.withLock { $0[number] = stage } }
                comes("reads the questions")
                let (input, output) = (toService[0], fromService[1])
                _ = fcntl(output, F_SETNOSIGPIPE, 1)
                startThread { [self] in
                    var count = 0
                    while count != questionsUntilEnd, let request = AccessibilityChannel.read(AccessibilityChannel.Request.self, from: input) {
                        count += 1
                        questions.withLock { $0.append(request.question) }
                        guard let outcome = outcome(request.question) else { continue }
                        _ = AccessibilityChannel.write(AccessibilityChannel.Reply(number: request.number, outcome: outcome), to: output)
                    }
                    // The process goes away. The app then closes where it wrote the
                    // questions, and where it read the answers. Its answers end with a
                    // message of no length, which is no message and ends the reading as the
                    // end of a pipe does. `shutdown` does not do here: macOS does not always
                    // wake a thread that begins to read the other end at that moment.
                    var end: UInt32 = 0
                    _ = write(output, &end, MemoryLayout.size(ofValue: end))
                    comes("has ended its answers and waits for the app to close the questions")
                    var byte: UInt8 = 0
                    while read(input, &byte, 1) > 0 {}
                    comes("waits for the app to close the answers")
                    while read(output, &byte, 1) > 0 {}
                    close(input)
                    close(output)
                    stages.withLock { $0[number] = nil }
                    closed.withLock { $0 += 1 }
                }
                return AccessibilityRun.Started(name: "test \(number)", questions: toService[1], answers: fromService[0]) { [self] in
                    ends.withLock { $0 += 1 }
                }
            }
        }
    }

    private static let element = AccessibilityElement(process: 10, role: "AXButton", title: "Send", window: "Message")

    /// The time of the readers and runs of a test. It passes when the test moves it and
    /// not otherwise: a busy Mac ends no question and brings no start of the process.
    private let time = TestAccessibilityClock()

    /// The log says why nothing told who had the keyboard and how long a slow answer took;
    /// an answer that came soon is not mentioned.
    @Test func theLogSaysWhyNothingToldWhoHadTheKeyboard() {
        let found = AccessibilityAnswer.focus(AccessibilityFocus(process: 10))
        #expect(AccessibilityReader.note(onKeyboard: found, after: 0.05) == nil)
        #expect(AccessibilityReader.note(onKeyboard: .excluded, after: 0.05) == nil)
        #expect(AccessibilityReader.note(onKeyboard: .focus(nil), after: 0.05) == nil)
        #expect(AccessibilityReader.note(onKeyboard: found, after: 0.3) == "The answer about who has the keyboard came after 300 ms.")
        let nameless = AccessibilityAnswer.focus(AccessibilityFocus(process: 10, application: .unknown))
        let notes = [nameless, .focusUnknown(failed: .element, error: -25204), .focusUnknown(failed: .subrole, error: -25204), nil].map { AccessibilityReader.note(onKeyboard: $0, after: 0) }
        #expect(notes.allSatisfy { $0?.hasPrefix("Who has the keyboard is not known: ") == true } && Set(notes).count == 4)
        // Two errors of one request are told apart.
        #expect(notes[1]?.contains("error -25204") == true)
    }

    @Test func questionsAreAnsweredByTheProcess() async {
        let content = WindowContent(lines: ["Button: Send"], elementCount: 3, isTruncated: false)
        let service = Service { question in
            switch question {
            case .permission: .permitted
            case .element: .element(Self.element)
            case .focus(let readsSelection, _): .focus(AccessibilityFocus(process: 10, selection: readsSelection ? "chosen" : nil))
            case .focusedWindow(let process): .focusedWindow(AccessibilityWindow(id: UInt(process) + 1, title: "Notes"))
            case .windowContent(_, let asksForTree): .windowContent(content, tree: asksForTree ? .taken : nil)
            case .windowDocument: .windowDocument(url: "https://example.com/", document: nil)
            case .notifications: .notifications([.init(identifier: nil, frame: CGRect(x: 1, y: 2, width: 3, height: 4), area: .zero)])
            case .press(_, let button): .pressed(button == "Full Disk Access")
            }
        }
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
        #expect(await reader.isPermitted())
        #expect(await reader.press(button: "Full Disk Access", of: 10))
        #expect(await reader.press(button: "Files & Folders", of: 10) == false)
        #expect(await reader.element(at: CGPoint(x: 4, y: 5)) == .answered(.value(Self.element)))
        #expect(await reader.focus(readsSelection: true) == .answered(.value(AccessibilityFocus(process: 10, selection: "chosen"))))
        #expect(await reader.focusedWindow(of: 41) == .answered(AccessibilityWindow(id: 42, title: "Notes")))
        let read = await reader.windowContent(of: 10, asksForTree: true).answer
        #expect(read?.content == content && read?.tree == .taken)
        #expect(await reader.windowDocument(of: 10, observation: 0).answer?.url == "https://example.com/")
        let banners = await Task.detached { reader.notifications(of: 10) }.value
        #expect(banners?.first?.frame == CGRect(x: 1, y: 2, width: 3, height: 4))
        // One process answered them all.
        #expect(service.starts.withLock { $0 } == 1)
        #expect(service.questions.withLock { $0 }.contains(.element(x: 4, y: 5)))
    }

    /// While the app may not use the Accessibility API, no process is started and nothing
    /// is asked.
    @Test func nothingIsAskedWithoutThePermission() async {
        let service = Service(answer: { _ in .permitted })
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { false }
        #expect(await reader.isPermitted() == false)
        #expect(await reader.focus(readsSelection: false) == .unanswered)
        #expect(service.starts.withLock { $0 } == 0)
    }

    /// A question that the process refuses, does not take or cannot answer in a message has
    /// no answer. That is told apart from an answer that says there is nothing.
    @Test(arguments: [AccessibilityOutcome.refused, .busy, .tooLong]) func noAnswerIsToldApartFromAnAnswerOfNothing(_ outcome: AccessibilityOutcome) async {
        let service = Service { question in question == .permission ? .answer(.permitted) : outcome }
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
        #expect(await reader.isPermitted())
        #expect(await reader.element(at: .zero) == .unanswered)
        #expect(await reader.focus(readsSelection: true) == .unanswered)
        #expect(await reader.focusedWindow(of: 10) == .unanswered)
        #expect(await reader.windowDocument(of: 10, observation: 0).answer == nil)
        #expect(await reader.windowContent(of: 10, asksForTree: false).answer == nil)
        // The run goes on: only the one question had no answer.
        #expect(await reader.isPermitted())
        #expect(service.starts.withLock { $0 } == 1)
        let nothing = Service(answer: { _ in .focusedWindow(nil) })
        #expect(await AccessibilityReader(launch: nothing.launch, clock: time.clock) { true }.focusedWindow(of: 10) == .answered(nil))
    }

    /// A process that does not answer in time is ended, and what waited for it gets no
    /// answer. From then on nothing waits for the process: every question has no answer at
    /// once, until another run has answered a question of the reader's own.
    @Test func aProcessThatHangsIsNotWaitedForAgain() async throws {
        let hangs = Mutex(true)
        let service = Service { _ in hangs.withLock { $0 } ? nil : .answer(.permitted) }
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
        async let first = reader.isPermitted()
        // The process is up and has the question, and the question's time is over.
        try await wait(until: "the process has the question") { service.questions.withLock { $0.count } == 1 }
        time.advance(by: AccessibilityReader.limit)
        #expect(await first == false)
        // The run has ended by the time its question gets no answer, so a question asked
        // at once is not given to the process that is being ended.
        #expect(service.ends.withLock { $0 } == 1)
        #expect(await reader.focus(readsSelection: false) == .unanswered)
        // Neither is another process started for it, or waited for. The time stands
        // still: a question that waited for anything would return only when the test's
        // clock lets it go at the limit of a wait, with an issue.
        let asked = service.questions.withLock { $0.count }
        let waiting = time.waiting
        for _ in 0..<10 {
            #expect(await reader.element(at: .zero) == .unanswered)
            #expect(reader.notifications(of: 10) == nil)
        }
        // So it is until the time to the next start is over, to its last millisecond.
        hangs.withLock { $0 = false }
        let next = time.now + AccessibilityReader.startInterval
        time.advance(to: next - .milliseconds(1))
        #expect(await reader.isPermitted() == false)
        // Nothing began to wait: no run was made, and no question was given to one.
        #expect(time.waiting == waiting)
        #expect(service.starts.withLock { $0 } == 1 && service.questions.withLock { $0.count } == asked)
        // Then a question begins another run. It has no answer itself, and the run is
        // given none until it has answered the reader.
        time.advance(to: next)
        #expect(await reader.isPermitted() == false)
        // A run was made: it waits for the start of its process.
        try #require(time.waiting > waiting)
        try await wait(until: "the process is started") { service.starts.withLock { $0 } == 2 }
        // A run that was started after another has to answer the reader first.
        try await wait(until: "the process has answered the reader") { await reader.isPermitted() }
        #expect(service.starts.withLock { $0 } == 2)
    }

    /// A run that was started to see whether the process works again and that does not
    /// answer either is ended, and is given the reader's question only.
    @Test func aProcessThatStillHangsIsEndedAgain() async throws {
        let service = Service { _ in nil }
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
        async let first = reader.isPermitted()
        try await wait(until: "the process has the question") { service.questions.withLock { $0.count } == 1 }
        time.advance(by: AccessibilityReader.limit)
        #expect(await first == false)
        #expect(service.ends.withLock { $0 } == 1)
        time.advance(to: time.now + AccessibilityReader.startInterval)
        // The question that begins the run, and each one after it, has no answer at once.
        for _ in 0..<3 { #expect(await reader.focus(readsSelection: false) == .unanswered) }
        try await wait(until: "the process has the question") { service.questions.withLock { $0.count } == 2 }
        // The time of the reader's question is over.
        time.advance(by: AccessibilityReader.limit)
        #expect(service.ends.withLock { $0 } == 2)
        #expect(service.questions.withLock { $0 } == [.permission, .permission])
    }

    /// A process that keeps failing is started later each time: after the time between two
    /// starts, then twice that, then four times, and so on up to the longest time. Each
    /// time is counted from the end of the run before, to the millisecond.
    @Test func aProcessThatKeepsFailingIsStartedLessAndLessOften() async throws {
        #expect(AccessibilityReader.startInterval == 1 && AccessibilityReader.longestStartInterval == 60)
        // The process never answers: each run ends when the time of its question is over.
        let service = Service { _ in nil }
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
        async let first = reader.isPermitted()
        try await wait(until: "the process has the question") { service.questions.withLock { $0.count } == 1 }
        time.advance(by: AccessibilityReader.limit)
        #expect(await first == false)
        for (number, seconds) in [1, 2, 4, 8, 16, 32, 60, 60].enumerated() {
            let next = time.now + .seconds(seconds)
            time.advance(to: next - .milliseconds(1))
            let waiting = time.waiting
            #expect(await reader.isPermitted() == false)
            // Nothing began to wait: no run was made.
            #expect(time.waiting == waiting && service.starts.withLock { $0 } == number + 1)
            time.advance(to: next)
            #expect(await reader.isPermitted() == false)
            // A run was made: it waits for the start of its process. That process comes
            // up and has the reader's question.
            try #require(time.waiting > waiting)
            try await wait(until: "the process has the question") { service.questions.withLock { $0.count } == number + 2 }
            #expect(service.starts.withLock { $0 } == number + 2)
            time.advance(by: AccessibilityReader.limit)
        }
    }

    /// When a process has answered, the next one that fails is started again after the
    /// shortest time, however long the time had become before.
    @Test func aProcessThatAnsweredIsStartedAgainSoon() async throws {
        let hangs = Mutex(true)
        let service = Service { _ in hangs.withLock { $0 } ? nil : .answer(.permitted) }
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
        // Two runs have no answer: the third start is two seconds after the second run.
        async let first = reader.isPermitted()
        try await wait(until: "the process has the question") { service.questions.withLock { $0.count } == 1 }
        time.advance(by: AccessibilityReader.limit)
        #expect(await first == false)
        time.advance(by: .seconds(1))
        #expect(await reader.isPermitted() == false)
        try await wait(until: "the process has the question") { service.questions.withLock { $0.count } == 2 }
        time.advance(by: AccessibilityReader.limit)
        // The third run answers.
        hangs.withLock { $0 = false }
        time.advance(by: .seconds(2))
        #expect(await reader.isPermitted() == false)
        // A run that was started after another has to answer the reader first.
        try await wait(until: "the process has answered the reader") { await reader.isPermitted() }
        #expect(service.starts.withLock { $0 } == 3)
        // Then its process answers nothing more, and the run is ended.
        hangs.withLock { $0 = true }
        let asked = service.questions.withLock { $0.count }
        async let last = reader.isPermitted()
        try await wait(until: "the process has the question") { service.questions.withLock { $0.count } == asked + 1 }
        time.advance(by: AccessibilityReader.limit)
        #expect(await last == false)
        // The next start is one second later, not four.
        let next = time.now + AccessibilityReader.startInterval
        time.advance(to: next - .milliseconds(1))
        let waiting = time.waiting
        #expect(await reader.isPermitted() == false)
        #expect(time.waiting == waiting)
        time.advance(to: next)
        #expect(await reader.isPermitted() == false)
        // A run was made: it waits for the start of its process.
        try #require(time.waiting > waiting)
        try await wait(until: "the process is started") { service.starts.withLock { $0 } == 4 }
    }

    /// A question's time counts from when it is asked: a process that does not come up is
    /// not waited for beyond it, and is waited for until then. While its start has not
    /// returned no other is begun, and when it comes up after all it is ended.
    @Test func theTimeLimitIncludesTheStartOfTheProcess() async throws {
        let release = DispatchSemaphore(value: 0)
        // The start that waits is let go when the test ends, however it ends.
        defer { release.signal() }
        let service = Service(answer: { _ in .permitted })
        let ended = Mutex(0)
        let begun = Mutex(0)
        let slow = AccessibilityReader.Launch {
            begun.withLock { $0 += 1 }
            release.wait()
            var started = try service.launch.start()
            let end = started.end
            started.end = {
                ended.withLock { $0 += 1 }
                end()
            }
            return started
        }
        let reader = AccessibilityReader(launch: slow, clock: time.clock) { true }
        // Another question of the same run gets no answer with it, and waits on no lock.
        async let other = reader.focusedWindow(of: 10)
        async let permitted = reader.isPermitted()
        // The start of the run and both questions wait for their time, which is the same.
        try await wait(until: "the questions wait for their time") { time.waiting == 3 }
        let over = time.now + AccessibilityReader.limit
        time.advance(to: over - .milliseconds(1))
        #expect(time.waiting == 3)
        time.advance(to: over)
        #expect(await permitted == false)
        #expect(await other == .unanswered)
        // One start was begun for both. No other is begun while it has not returned,
        // however long after.
        time.advance(by: .seconds(600))
        let waiting = time.waiting
        #expect(await reader.isPermitted() == false)
        #expect(time.waiting == waiting && begun.withLock { $0 } == 1)
        release.signal()
        // The process that started too late is ended, and both pipes to it are closed.
        try await service.waitUntilClosed()
        #expect(ended.withLock { $0 } == 1)
    }

    /// The notifications, which an image waits for, have a short time of their own. A
    /// process that is still starting when it is over is left to start: the question has
    /// no answer. Nothing more waits for that process: the next questions have no answer
    /// at once, until it has answered the reader's own question, and then they are
    /// answered by the same process.
    @Test func aQuestionThatOutlivesItsTimeDuringAStartIsTheOnlyOneThatWaits() async throws {
        let service = Service(answer: { question in
            if case .notifications = question { .notifications([]) } else { .permitted }
        })
        let release = DispatchSemaphore(value: 0)
        // The start that waits is let go when the test ends, however it ends.
        defer { release.signal() }
        let slow = AccessibilityReader.Launch {
            release.wait()
            return try service.launch.start()
        }
        let reader = AccessibilityReader(launch: slow, clock: time.clock) { true }
        let first = Task.detached { reader.notifications(of: 10) }
        // The start of the run, the question, and the image that waits for its answer.
        try await wait(until: "the questions wait for their time") { time.waiting == 3 }
        let over = time.now + AccessibilityReader.notificationLimit
        time.advance(to: over - .milliseconds(1))
        #expect(time.waiting == 3)
        time.advance(to: over)
        #expect(await first.value == nil)
        // The process is still starting. A question that has two seconds does not wait
        // for it, and neither does the next image: the time stands still.
        #expect(await reader.focus(readsSelection: false) == .unanswered)
        #expect(reader.notifications(of: 10) == nil)
        release.signal()
        try await wait(until: "the process has read the notifications") { reader.notifications(of: 10) != nil }
        #expect(reader.notifications(of: 10) == [])
        #expect(service.starts.withLock { $0 } == 1 && service.ends.withLock { $0 } == 0)
        // The process was given the reader's question before any other, and no question
        // whose time was over.
        #expect(service.questions.withLock { $0.first } == .permission)
    }

    /// A question about the moment, who has the keyboard or what is at a place, is not
    /// left to wait for a process that has not answered yet: the process would answer it,
    /// and the ones that waited with it, from one reading made when it is up. It has no
    /// answer at once, and the process is given the reader's own question in its place.
    /// Once the process has answered, such questions are given to it.
    @Test func aQuestionOfTheMomentIsNotGivenToAProcessThatHasNotAnswered() async throws {
        let service = Service(answer: { question in
            switch question {
            case .focus: .focus(AccessibilityFocus(process: 10))
            case .element: .element(Self.element)
            default: .permitted
            }
        })
        let release = DispatchSemaphore(value: 0)
        // The start that waits is let go when the test ends, however it ends.
        defer { release.signal() }
        let slow = AccessibilityReader.Launch {
            release.wait()
            return try service.launch.start()
        }
        let reader = AccessibilityReader(launch: slow, clock: time.clock) { true }
        // The time stands still: a question that waited for the process would return only
        // when the test's clock lets it go at the limit of a wait, with an issue.
        #expect(await reader.focus(readsSelection: false) == .unanswered)
        #expect(await reader.element(at: .zero) == .unanswered)
        #expect(await reader.focus(readsSelection: false) == .unanswered)
        release.signal()
        try await wait(until: "the process has answered a question of the moment") { await reader.focus(readsSelection: false) != .unanswered }
        #expect(await reader.focus(readsSelection: false) == .answered(.value(AccessibilityFocus(process: 10))))
        #expect(await reader.element(at: .zero) == .answered(.value(Self.element)))
        // The questions asked before the process had answered were never given to it.
        let questions = service.questions.withLock { $0 }
        #expect(questions.first == .permission && questions.count { $0 == .element(x: 0, y: 0) } == 1)
        #expect(service.starts.withLock { $0 } == 1)
    }

    /// Only the questions about the moment are held back from a process that has not
    /// answered yet. Every other question is given to it meanwhile: the notifications on
    /// screen are read for a picture taken while the first key waits for the process.
    @Test func aQuestionOfTheMomentHoldsNoOtherQuestionBack() async throws {
        // The process does not answer the reader's own question, so nothing shows the
        // reader that it is up but the answer to another question.
        let service = Service { question in
            switch question {
            case .permission: nil
            case .notifications: .answer(.notifications([]))
            default: .answer(.focus(AccessibilityFocus(process: 10)))
            }
        }
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
        #expect(await reader.focus(readsSelection: false) == .unanswered)
        let banners = await Task.detached { reader.notifications(of: 10) }.value
        #expect(banners == [])
        // That answer shows that the process reads its questions as they come.
        #expect(await reader.focus(readsSelection: false) == .answered(.value(AccessibilityFocus(process: 10))))
        #expect(service.starts.withLock { $0 } == 1 && service.ends.withLock { $0 } == 0)
    }

    /// A run that has ended is freed when its maker lets go of it: it keeps nothing that
    /// keeps it, whether its process could be started or not.
    @Test func aRunThatEndedIsFreed() async throws {
        struct NoProcess: Error {}
        let ends = Mutex(0)
        weak var failed: AccessibilityRun?
        weak var started: AccessibilityRun?
        let service = Service(answer: { _ in .permitted })
        do {
            let run = AccessibilityRun(start: { throw NoProcess() }, first: { _, _ in }, ended: { _ in ends.withLock { $0 += 1 } }, clock: time.clock)
            failed = run
            let other = AccessibilityRun(start: service.launch.start, first: { _, _ in }, outlived: { _ in }, ended: { _ in ends.withLock { $0 += 1 } }, clock: time.clock)
            started = other
            let outcome = await withCheckedContinuation { continuation in
                other.ask(AccessibilityChannel.Request(number: 1, question: .permission), before: time.now + .seconds(10)) { continuation.resume(returning: $0) }
            }
            #expect(outcome == .answer(.permitted))
            other.end()
        }
        try await wait(until: "both runs have ended") { ends.withLock { $0 } == 2 }
        try await wait(until: "both runs are freed") { failed == nil && started == nil }
        #expect(failed == nil && started == nil)
        try await service.waitUntilClosed()
    }

    /// A process that does not answer the question about the notifications is ended when
    /// that question's short time is over, and the next image does not wait at all.
    @Test func theNotificationsAreNotWaitedForBeyondTheirTime() async throws {
        let service = Service { _ in nil }
        let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
        // The process is up before the question, so its start is not what takes the time.
        async let first = reader.isPermitted()
        try await wait(until: "the process has the question") { service.questions.withLock { !$0.isEmpty } }
        let banners = Task.detached { reader.notifications(of: 10) }
        // The start of the run and the first question, then this question and the image
        // that waits for its answer.
        try await wait(until: "the questions wait for their time") { time.waiting == 4 }
        // A question about an element has two seconds; this one has less than half a second.
        let over = time.now + AccessibilityReader.notificationLimit
        time.advance(to: over - .milliseconds(1))
        #expect(time.waiting == 4)
        time.advance(to: over)
        #expect(await banners.value == nil)
        #expect(await first == false)
        #expect(service.ends.withLock { $0 } == 1)
        // The time stands still: an image that waited would return only when the test's
        // clock lets it go at the limit of a wait, with an issue.
        #expect(reader.notifications(of: 10) == nil)
    }

    /// A real process that lives and neither reads nor answers is ended when the first
    /// question's time is over, and is gone afterwards, with nothing of it left behind.
    @Test func aProcessThatNeitherReadsNorAnswersIsEndedAndGone() async throws {
        let processes = Mutex<[pid_t]>([])
        let real = AccessibilityReader.Launch.process(URL(filePath: "/bin/sleep"), arguments: ["120"])
        let launch = AccessibilityReader.Launch {
            let started = try real.start()
            processes.withLock { $0.append(pid_t(started.name) ?? 0) }
            return started
        }
        let reader = AccessibilityReader(launch: launch, clock: time.clock) { true }
        async let permitted = reader.isPermitted()
        try await wait(until: "the process is started") { processes.withLock { !$0.isEmpty } }
        time.advance(by: AccessibilityReader.limit)
        #expect(await permitted == false)
        let process = try #require(processes.withLock { $0 }.first)
        #expect(process > 0)
        // The system has taken the ended process back: its number names nothing.
        try await wait(until: "the process is gone") { kill(process, 0) != 0 }
        #expect(kill(process, 0) == -1 && errno == ESRCH)
    }

    /// The app keeps no copy of the ends of the pipes that the process holds: when the
    /// process is gone, its answers end and nothing takes a question.
    @Test func theEndOfTheProcessIsTheEndOfItsPipes() throws {
        let started = try AccessibilityReader.Launch.process(URL(filePath: "/bin/sleep"), arguments: ["120"]).start()
        defer {
            close(started.questions)
            close(started.answers)
        }
        #expect(fcntl(started.questions, F_GETFD) & FD_CLOEXEC != 0 && fcntl(started.answers, F_GETFD) & FD_CLOEXEC != 0)
        started.end()
        var byte: UInt8 = 0
        #expect(read(started.answers, &byte, 1) == 0)
        _ = fcntl(started.questions, F_SETNOSIGPIPE, 1)
        #expect(write(started.questions, &byte, 1) == -1 && errno == EPIPE)
    }

    /// Questions asked from many threads while the process goes away are each answered
    /// once, and no pipe is left open or used after it was closed, run after run.
    @Test func questionsAskedWhileTheProcessEndsAreEachAnsweredOnce() async throws {
        for _ in 0..<3 {
            let service = Service(questionsUntilEnd: 40) { _ in .answer(.permitted) }
            let reader = AccessibilityReader(launch: service.launch, clock: time.clock) { true }
            let answers = Mutex(0)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<300 {
                    group.addTask {
                        _ = await reader.isPermitted()
                        answers.withLock { $0 += 1 }
                    }
                }
            }
            #expect(answers.withLock { $0 } == 300)
            #expect(service.starts.withLock { $0 } == 1)
            try await service.waitUntilClosed()
        }
    }

    /// As many questions wait for one run as may, and one more has no answer at once:
    /// one for each of the 256 events that may wait in the recorder of input, and 64 for
    /// what else is read. The process of the test never answers.
    @Test func aQuestionBeyondWhatMayWaitIsNotAsked() async throws {
        #expect(InputEventRecorder.maximumWaitingCount == 256 && AccessibilityRun.maximumWaiting == 320)
        let service = Service { _ in nil }
        let run = AccessibilityRun(start: service.launch.start, first: { _, _ in }, clock: time.clock)
        let answered = Mutex<[UInt64]>([])
        for number in 1...321 {
            run.ask(AccessibilityChannel.Request(number: UInt64(number), question: .permission), before: time.now + .seconds(60)) { outcome in
                #expect(outcome == nil)
                answered.withLock { $0.append(UInt64(number)) }
            }
            // Each of the 320 waits; the one after them has no answer before `ask` returns.
            #expect(answered.withLock { $0 } == (number == 321 ? [321] : []))
        }
        // The questions that waited have no answer when the run ends.
        run.end()
        try await wait(until: "every question has its answer") { answered.withLock { $0.count } == 321 }
    }

    /// A real process that ends at once, one that cannot be started, and one that answers
    /// what is no answer: each gives no answer, and none stops the app.
    @Test(arguments: ["/usr/bin/false", "/nonexistent/accessibility", "/bin/cat"])
    func aProcessThatFailsGivesNoAnswer(_ path: String) async {
        let reader = AccessibilityReader(launch: .process(URL(filePath: path), arguments: [])) { true }
        #expect(await reader.isPermitted() == false)
        #expect(await reader.element(at: .zero) == .unanswered)
    }

    /// The clock of the app calls nothing before its time and ends a wait at its time, or
    /// when the signal comes.
    @Test func theClockOfTheAppKeepsItsTimes() async {
        let clock = AccessibilityClock.real
        let time = clock.now() + .milliseconds(50)
        let called = await withCheckedContinuation { continuation in
            clock.after(time) { continuation.resume(returning: clock.now()) }
        }
        #expect(called >= time)
        let signal = DispatchSemaphore(value: 0)
        let end = clock.now() + .milliseconds(50)
        #expect(clock.waits(signal, end) == false)
        #expect(clock.now() >= end)
        signal.signal()
        #expect(clock.waits(signal, clock.now() + .seconds(600)))
    }

    /// The test's own process is seen to end by whoever reads its answers, also when the
    /// reading begins in the same moment.
    @Test func theEndOfTheTestsProcessIsAlwaysSeen() async throws {
        let service = Service { _ in .permitted }
        for _ in 0..<400 {
            for _ in 0..<20 {
                let started = try service.launch.start()
                startThread {
                    #expect(AccessibilityChannel.read(AccessibilityChannel.Reply.self, from: started.answers) == nil)
                    close(started.answers)
                }
                close(started.questions)
            }
            try await service.waitUntilClosed()
        }
    }

    /// The messages keep every part of a question and an answer, also several in a row.
    @Test func messagesCrossAPipeWhole() throws {
        let pipe = Pipe()
        let read = pipe.fileHandleForReading.fileDescriptor, write = pipe.fileHandleForWriting.fileDescriptor
        let questions: [AccessibilityQuestion] = [
            .permission, .element(x: 1.5, y: -2), .focus(readsSelection: true), .focus(readsSelection: false),
            .focusedWindow(process: 1), .windowContent(process: 2, asksForTree: true), .windowDocument(process: 3, observation: 7), .notifications(process: 4),
        ]
        for (number, question) in questions.enumerated() {
            #expect(AccessibilityChannel.write(AccessibilityChannel.Request(number: UInt64(number), question: question), to: write) == .sent)
        }
        for (number, question) in questions.enumerated() {
            let request = try #require(AccessibilityChannel.read(AccessibilityChannel.Request.self, from: read))
            #expect(request.number == UInt64(number) && request.question == question)
        }
        let content = WindowContent(lines: ["a"], elementCount: 1, isTruncated: true)
        let outcomes: [AccessibilityOutcome] = [
            .refused, .busy, .tooLong, .answer(.permitted), .answer(.elementUnknown), .answer(.element(Self.element)),
            .answer(.focus(AccessibilityFocus(process: 3, subrole: AccessibilityFocus.secureTextFieldSubrole, isSelectionCut: true))), .answer(.focusUnknown(failed: .element, error: -25204)), .answer(.focusUnknown(failed: .subrole, error: -25204)), .answer(.focusedWindow(nil)), .answer(.focusedWindow(AccessibilityWindow(id: 7, title: "a", document: "/tmp/a.txt"))), .answer(.windowContent(content, tree: .unanswered)),
            .answer(.windowDocument(url: nil, document: "/tmp/a.txt")), .answer(.notifications(nil)),
        ]
        for outcome in outcomes {
            #expect(AccessibilityChannel.write(AccessibilityChannel.Reply(number: 9, outcome: outcome), to: write) == .sent)
            #expect(AccessibilityChannel.read(AccessibilityChannel.Reply.self, from: read)?.outcome == outcome)
        }
        // A message of another version is no message, and so is one that says no version:
        // nothing of it is taken, with what it does not say read as said.
        struct Unversioned: Encodable {
            var number: UInt64 = 9
            var outcome = AccessibilityOutcome.answer(.permitted)
        }
        #expect(AccessibilityChannel.write(AccessibilityChannel.Reply(version: AccessibilityChannel.version - 1, number: 9, outcome: .answer(.permitted)), to: write) == .sent)
        #expect(AccessibilityChannel.read(AccessibilityChannel.Reply.self, from: read) == nil)
        #expect(AccessibilityChannel.write(Unversioned(), to: write) == .sent)
        #expect(AccessibilityChannel.read(AccessibilityChannel.Reply.self, from: read) == nil)
        #expect(AccessibilityChannel.write(AccessibilityChannel.Request(version: AccessibilityChannel.version + 1, number: 9, question: .permission), to: write) == .sent)
        #expect(AccessibilityChannel.read(AccessibilityChannel.Request.self, from: read) == nil)
        // An element or a focus that does not say its app is none either.
        struct Appless: Encodable {
            var process: pid_t = 10
        }
        let appless = try PropertyListEncoder().encode(Appless())
        #expect((try? PropertyListDecoder().decode(AccessibilityElement.self, from: appless)) == nil)
        #expect((try? PropertyListDecoder().decode(AccessibilityFocus.self, from: appless)) == nil)
        let whole = try PropertyListEncoder().encode(AccessibilityFocus(process: 10))
        #expect(try PropertyListDecoder().decode(AccessibilityFocus.self, from: whole) == AccessibilityFocus(process: 10, application: .noApp))
        // The end of the pipe, and what is no message, is no message.
        #expect(AccessibilityChannel.write(AccessibilityChannel.Request(number: 1, question: .permission), to: write) == .sent)
        #expect(AccessibilityChannel.read(AccessibilityChannel.Reply.self, from: read) == nil)
        try pipe.fileHandleForWriting.close()
        #expect(AccessibilityChannel.read(AccessibilityChannel.Request.self, from: read) == nil)
    }

    /// A message that is too long is not written at all, and a write to a pipe that nobody
    /// reads gives up at its deadline.
    @Test func aWriteDoesNotWaitForAProcessThatDoesNotRead() throws {
        let pipe = Pipe()
        let write = pipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(write, F_SETFL, fcntl(write, F_GETFL) | O_NONBLOCK)
        let line = String(repeating: "a", count: 1 << 20)
        // Each line is another: a property list holds a text that repeats only once.
        let long = WindowContent(lines: (0..<17).map { "\($0)" + line }, elementCount: 1, isTruncated: false)
        #expect(AccessibilityChannel.write(AccessibilityChannel.Reply(number: 1, outcome: .answer(.windowContent(long, tree: nil))), to: write) == .tooLong)
        let fits = WindowContent(lines: [line], elementCount: 1, isTruncated: false)
        // The pipe takes a part of the message and no more. The write gives up when the
        // clock it is given says that its time is over, and not before: here that is the
        // twentieth time the clock is read.
        let start = DispatchTime.now()
        let deadline = start + .milliseconds(10)
        let looks = Mutex(0)
        let sent = AccessibilityChannel.write(
            AccessibilityChannel.Reply(number: 1, outcome: .answer(.windowContent(fits, tree: nil))), to: write, before: deadline,
            now: { looks.withLock { $0 += 1; return $0 < 20 ? start : deadline } }
        )
        #expect(sent == .failed)
        #expect(looks.withLock { $0 } == 20)
        // Nothing is written after its time, also where there is room to write.
        let free = Pipe()
        let late = AccessibilityChannel.write(AccessibilityChannel.Request(number: 1, question: .permission), to: free.fileHandleForWriting.fileDescriptor, before: .now() - .seconds(5))
        #expect(late == .failed)
        try free.fileHandleForWriting.close()
        #expect(free.fileHandleForReading.availableData.isEmpty)
    }
}

/// Starts a thread at the quality of service of the tests that wait for it.
private func startThread(_ work: @escaping @Sendable () -> Void) {
    let thread = Thread(block: work)
    thread.qualityOfService = .userInitiated
    thread.start()
}
