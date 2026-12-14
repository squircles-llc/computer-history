import AppKit
import Foundation
import Synchronization
import Testing
@testable import App

/// The app's side of its accessibility process, with a process of the test's own that gives
/// generated answers: no request is made of any app.
@Suite(.timeLimit(.minutes(1))) struct AccessibilityReaderTests {
    /// A process that runs in this one: a thread that reads the questions and writes what
    /// the test answers. The questions come over a pipe as the real process has it. The
    /// answers go over a socket, which lets this side see when the app's side closed its end.
    private final class Service: Sendable {
        let starts = Mutex(0)
        let ends = Mutex(0)
        /// Signaled once for each start, when the app closed both of its ends.
        let closed = DispatchSemaphore(value: 0)

        /// Whether the app closed both of its ends of one more start, within ten seconds.
        func waitsUntilClosed() -> Bool { closed.wait(timeout: .now() + 10) == .success }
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
                    // The process goes away: its answers end. The app then closes where it
                    // wrote the questions, and where it read the answers.
                    shutdown(output, SHUT_WR)
                    var byte: UInt8 = 0
                    while read(input, &byte, 1) > 0 {}
                    while read(output, &byte, 1) > 0 {}
                    close(input)
                    close(output)
                    closed.signal()
                }
                return AccessibilityRun.Started(name: "test \(number)", questions: toService[1], answers: fromService[0]) { [self] in
                    ends.withLock { $0 += 1 }
                }
            }
        }
    }

    private static let element = AccessibilityElement(process: 10, role: "AXButton", title: "Send", window: "Message")

    @Test func questionsAreAnsweredByTheProcess() async {
        let content = WindowContent(lines: ["Button: Send"], elementCount: 3, isTruncated: false)
        let service = Service { question in
            switch question {
            case .permission: .permitted
            case .element: .element(Self.element)
            case .focus(let readsSelection, _): .focus(AccessibilityFocus(process: 10, selection: readsSelection ? "chosen" : nil))
            case .focusedWindow(let process): .focusedWindow(UInt(process) + 1)
            case .windowContent(_, let asksForTree): .windowContent(content, tree: asksForTree ? .taken : nil)
            case .windowDocument: .windowDocument(url: "https://example.com/", document: nil)
            case .notifications: .notifications([.init(identifier: nil, frame: CGRect(x: 1, y: 2, width: 3, height: 4), area: .zero)])
            case .press(_, let button): .pressed(button == "Full Disk Access")
            }
        }
        let reader = AccessibilityReader(launch: service.launch) { true }
        #expect(await reader.isPermitted())
        #expect(await reader.press(button: "Full Disk Access", of: 10))
        #expect(await reader.press(button: "Files & Folders", of: 10) == false)
        #expect(await reader.element(at: CGPoint(x: 4, y: 5)) == .answered(.value(Self.element)))
        #expect(await reader.focus(readsSelection: true) == .answered(.value(AccessibilityFocus(process: 10, selection: "chosen"))))
        #expect(await reader.focusedWindow(of: 41) == .answered(42))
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
        let reader = AccessibilityReader(launch: service.launch) { false }
        #expect(await reader.isPermitted() == false)
        #expect(await reader.focus(readsSelection: false) == .unanswered)
        #expect(service.starts.withLock { $0 } == 0)
    }

    /// A question that the process refuses, does not take or cannot answer in a message has
    /// no answer. That is told apart from an answer that says there is nothing.
    @Test(arguments: [AccessibilityOutcome.refused, .busy, .tooLong]) func noAnswerIsToldApartFromAnAnswerOfNothing(_ outcome: AccessibilityOutcome) async {
        let service = Service { question in question == .permission ? .answer(.permitted) : outcome }
        let reader = AccessibilityReader(launch: service.launch) { true }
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
        #expect(await AccessibilityReader(launch: nothing.launch) { true }.focusedWindow(of: 10) == .answered(nil))
    }

    /// The longest a question about one element may take, as a time of the test's clock.
    private static let limit = Duration.seconds(2)

    /// Whether `condition` comes true within ten seconds. A run is started on its own queue,
    /// after the question that began it has its answer.
    private static func comes(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    /// How long something took.
    private static func time(_ work: () async -> Void) async -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        await work()
        return clock.now - start
    }

    /// A process that does not answer in time is ended, and what waited for it gets no
    /// answer. From then on nothing waits for the process: every question has no answer at
    /// once, until another run has answered a question of the reader's own.
    @Test func aProcessThatHangsIsNotWaitedForAgain() async throws {
        let hangs = Mutex(true)
        let service = Service { _ in hangs.withLock { $0 } ? nil : .answer(.permitted) }
        // The time to the next start is long, so that a slow Mac does not reach it unseen.
        let interval: TimeInterval = 4
        let reader = AccessibilityReader(launch: service.launch, startInterval: interval) { true }
        #expect(await reader.isPermitted() == false)
        // The run has ended by the time its question gets no answer, so a question asked
        // at once is not given to the process that is being ended.
        #expect(service.ends.withLock { $0 } == 1)
        #expect(await reader.focus(readsSelection: false) == .unanswered)
        // Neither is another process started for it, or waited for: twenty questions that
        // each waited for their time would take eight seconds and more.
        let asked = service.questions.withLock { $0.count }
        let took = await Self.time {
            for _ in 0..<10 {
                #expect(await reader.element(at: .zero) == .unanswered)
                #expect(reader.notifications(of: 10) == nil)
            }
        }
        #expect(took < .seconds(3))
        #expect(service.starts.withLock { $0 } == 1 && service.questions.withLock { $0.count } == asked)
        // After a while a question begins another run. It has no answer itself, and the
        // run is given none until it has answered the reader.
        hangs.withLock { $0 = false }
        try await Task.sleep(for: .seconds(interval) + .milliseconds(100))
        #expect(await reader.isPermitted() == false)
        #expect(await Self.comes { service.starts.withLock { $0 } == 2 })
        let deadline = ContinuousClock.now + .seconds(10)
        while await !reader.isPermitted(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await reader.isPermitted())
        #expect(service.starts.withLock { $0 } == 2)
    }

    /// A run that was started to see whether the process works again and that does not
    /// answer either is ended, and is given the reader's question only.
    @Test func aProcessThatStillHangsIsEndedAgain() async throws {
        let service = Service { _ in nil }
        let reader = AccessibilityReader(launch: service.launch, startInterval: 0.2) { true }
        #expect(await reader.isPermitted() == false)
        #expect(service.ends.withLock { $0 } == 1)
        let deadline = ContinuousClock.now + .seconds(20)
        while service.ends.withLock({ $0 }) < 2, ContinuousClock.now < deadline {
            #expect(await reader.focus(readsSelection: false) == .unanswered)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(service.ends.withLock { $0 } == 2)
        #expect(service.questions.withLock { $0.prefix(2) } == [.permission, .permission])
    }

    /// A process that keeps failing is started later each time: after the time between two
    /// starts, then twice that, then four times.
    @Test func aProcessThatKeepsFailingIsStartedLessAndLessOften() async throws {
        struct NoProcess: Error {}
        // Each start fails at once, so a run ends when its start is made.
        let starts = Mutex<[ContinuousClock.Instant]>([])
        let launch = AccessibilityReader.Launch {
            starts.withLock { $0.append(.now) }
            throw NoProcess()
        }
        let interval: TimeInterval = 0.5
        let reader = AccessibilityReader(launch: launch, startInterval: interval) { true }
        let deadline = ContinuousClock.now + .seconds(30)
        while starts.withLock({ $0.count }) < 4, ContinuousClock.now < deadline {
            #expect(await reader.isPermitted() == false)
            try await Task.sleep(for: .milliseconds(10))
        }
        let times = starts.withLock { $0 }
        try #require(times.count == 4)
        #expect(times[1] - times[0] >= .seconds(interval) - .milliseconds(50), "\(times[1] - times[0])")
        #expect(times[2] - times[1] >= .seconds(interval * 2) - .milliseconds(50), "\(times[2] - times[1])")
        #expect(times[3] - times[2] >= .seconds(interval * 4) - .milliseconds(50), "\(times[3] - times[2])")
    }

    /// A question's time counts from when it is asked: a process that does not come up is
    /// not waited for beyond it. While its start has not returned no other is begun, and
    /// when it comes up after all it is ended.
    @Test func theTimeLimitIncludesTheStartOfTheProcess() async throws {
        let release = DispatchSemaphore(value: 0)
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
        let reader = AccessibilityReader(launch: slow) { true }
        let took = await Self.time {
            // Another question of the same run gets no answer with it, and waits on no lock.
            async let other = reader.focusedWindow(of: 10)
            #expect(await reader.isPermitted() == false)
            #expect(await other == .unanswered)
        }
        #expect(took >= Self.limit - .milliseconds(100) && took < Self.limit + .seconds(6), "\(took)")
        // One start was begun for both. No other is begun while it has not returned,
        // however long after.
        try await Task.sleep(for: .seconds(AccessibilityReader.startInterval) + .milliseconds(200))
        #expect(await reader.isPermitted() == false)
        #expect(begun.withLock { $0 } == 1)
        release.signal()
        // The process that started too late is ended, and both pipes to it are closed.
        #expect(service.waitsUntilClosed())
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
        let slow = AccessibilityReader.Launch {
            release.wait()
            return try service.launch.start()
        }
        let reader = AccessibilityReader(launch: slow) { true }
        let took = await Self.time { #expect(reader.notifications(of: 10) == nil) }
        #expect(took < .milliseconds(900))
        // The process is still starting. A question that has two seconds does not wait for it.
        let next = await Self.time {
            #expect(await reader.focus(readsSelection: false) == .unanswered)
            #expect(reader.notifications(of: 10) == nil)
        }
        #expect(next < .milliseconds(300))
        release.signal()
        let deadline = ContinuousClock.now + .seconds(10)
        while reader.notifications(of: 10) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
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
        let slow = AccessibilityReader.Launch {
            release.wait()
            return try service.launch.start()
        }
        let reader = AccessibilityReader(launch: slow) { true }
        let took = await Self.time {
            #expect(await reader.focus(readsSelection: false) == .unanswered)
            #expect(await reader.element(at: .zero) == .unanswered)
            #expect(await reader.focus(readsSelection: false) == .unanswered)
        }
        #expect(took < .milliseconds(300))
        release.signal()
        let deadline = ContinuousClock.now + .seconds(10)
        while await reader.focus(readsSelection: false) == .unanswered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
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
        let reader = AccessibilityReader(launch: service.launch) { true }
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
            let run = AccessibilityRun(start: { throw NoProcess() }, first: { _, _ in }, ended: { _ in ends.withLock { $0 += 1 } })
            failed = run
            let other = AccessibilityRun(start: service.launch.start, first: { _, _ in }, outlived: { _ in }, ended: { _ in ends.withLock { $0 += 1 } })
            started = other
            let outcome = await withCheckedContinuation { continuation in
                other.ask(AccessibilityChannel.Request(number: 1, question: .permission), before: .now() + .seconds(10)) { continuation.resume(returning: $0) }
            }
            #expect(outcome == .answer(.permitted))
            other.end()
        }
        #expect(await Self.comes { ends.withLock { $0 } == 2 })
        let deadline = ContinuousClock.now + .seconds(10)
        while failed != nil || started != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(failed == nil && started == nil)
        #expect(service.waitsUntilClosed())
    }

    /// A process that does not answer the question about the notifications ends within
    /// that question's short time, and the next image does not wait at all.
    @Test func theNotificationsAreNotWaitedForBeyondTheirTime() async throws {
        let service = Service { _ in nil }
        let reader = AccessibilityReader(launch: service.launch) { true }
        // The process is up before the question, so its start is not what takes the time.
        async let first = reader.isPermitted()
        while service.questions.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        // A question about an element has two seconds; this one has less than half a second.
        let took = await Self.time { #expect(reader.notifications(of: 10) == nil) }
        #expect(took < .milliseconds(1500))
        #expect(await first == false)
        let next = await Self.time { #expect(reader.notifications(of: 10) == nil) }
        #expect(next < .milliseconds(300))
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
        let reader = AccessibilityReader(launch: launch) { true }
        #expect(await reader.isPermitted() == false)
        let process = try #require(processes.withLock { $0 }.first)
        #expect(process > 0)
        // The system has taken the ended process back: its number names nothing.
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(process, 0) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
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
            let reader = AccessibilityReader(launch: service.launch) { true }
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
            #expect(service.waitsUntilClosed())
        }
    }

    /// As many questions wait for one run as may, and one more has no answer at once:
    /// one for each of the 256 events that may wait in the recorder of input, and 64 for
    /// what else is read. The process of the test never answers.
    @Test func aQuestionBeyondWhatMayWaitIsNotAsked() async {
        #expect(InputEventRecorder.maximumWaitingCount == 256 && AccessibilityRun.maximumWaiting == 320)
        let service = Service { _ in nil }
        let run = AccessibilityRun(start: service.launch.start, first: { _, _ in })
        let answered = Mutex<[UInt64]>([])
        for number in 1...321 {
            run.ask(AccessibilityChannel.Request(number: UInt64(number), question: .permission), before: .now() + .seconds(60)) { outcome in
                #expect(outcome == nil)
                answered.withLock { $0.append(UInt64(number)) }
            }
            // Each of the 320 waits; the one after them has no answer before `ask` returns.
            #expect(answered.withLock { $0 } == (number == 321 ? [321] : []))
        }
        // The questions that waited have no answer when the run ends.
        run.end()
        #expect(await Self.comes { answered.withLock { $0.count } == 321 })
    }

    /// A real process that ends at once, one that cannot be started, and one that answers
    /// what is no answer: each gives no answer, and none stops the app.
    @Test(arguments: ["/usr/bin/false", "/nonexistent/accessibility", "/bin/cat"])
    func aProcessThatFailsGivesNoAnswer(_ path: String) async {
        let reader = AccessibilityReader(launch: .process(URL(filePath: path), arguments: [])) { true }
        #expect(await reader.isPermitted() == false)
        #expect(await reader.element(at: .zero) == .unanswered)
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
            .answer(.focus(AccessibilityFocus(process: 3, subrole: AccessibilityFocus.secureTextFieldSubrole, isSelectionCut: true))), .answer(.focusUnknown), .answer(.focusedWindow(nil)), .answer(.windowContent(content, tree: .unanswered)),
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
        let clock = ContinuousClock()
        #expect(AccessibilityChannel.write(AccessibilityChannel.Reply(number: 1, outcome: .answer(.windowContent(long, tree: nil))), to: write) == .tooLong)
        let fits = WindowContent(lines: [line], elementCount: 1, isTruncated: false)
        let start = clock.now
        let sent = AccessibilityChannel.write(AccessibilityChannel.Reply(number: 1, outcome: .answer(.windowContent(fits, tree: nil))), to: write, before: .now() + .milliseconds(300))
        #expect(sent == .failed)
        #expect(clock.now - start >= .milliseconds(250) && clock.now - start < .seconds(5))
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
