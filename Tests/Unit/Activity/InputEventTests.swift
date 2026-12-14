import AppKit
import Carbon
import Foundation
import Synchronization
import Testing
@testable import App

/// What becomes of the user's input in the activity log.
@Suite(.temporaryFolder) struct InputEventTests {
    private struct Log {
        let library: Library
        let location: LibraryLocation
        let recorder: ActivityRecorder
        let input: InputEventRecorder

        func events() async throws -> [App.EventRecord] {
            await recorder.drain()
            return try await library.events(from: .distantPast, to: .distantFuture)
        }
    }

    private func makeLog(
        frontBundleID: String? = "com.example.editor", isSecureEntry: Bool = false, isSecureInputOn: @escaping @MainActor @Sendable () -> Bool = { false },
        keyboard: (@Sendable () -> Asked<Excludable<KeyboardTarget>>)? = nil,
        element: @escaping @Sendable (CGPoint) -> InputElement? = { _ in nil }
    ) async throws -> Log {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        let library = try Library(location: location)
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        let context = InputContext.answering(
            frontBundleID: { frontBundleID }, isSecureInputOn: isSecureInputOn,
            keyboard: { _ in keyboard?() ?? .answered(.value(KeyboardTarget(isSecret: isSecureEntry))) }, element: { point, _ in element(point).map { .answered(.value($0)) } ?? .unanswered }
        )
        let input = InputEventRecorder(log: recorder, context: context, clock: TestClock())
        return Log(library: library, location: location, recorder: recorder, input: input)
    }

    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func key(_ characters: String, code: Int = kVK_ANSI_A, modifiers: [InputEvent.Modifier] = []) -> InputEvent {
        .keyDown(characters: characters, name: characters, keyCode: UInt16(code), modifiers: modifiers, isRepeat: false)
    }

    private func type(_ text: String, into input: InputEventRecorder, from offset: TimeInterval = 0) async {
        for (index, character) in text.enumerated() {
            await input.receive(key(String(character)), at: start.addingTimeInterval(offset + Double(index) * 0.1))?.value
        }
    }

    private func text(of event: App.EventRecord) throws -> String? {
        (try JSONSerialization.jsonObject(with: Data(event.value.utf8)) as? [String: Any])?["text"] as? String
    }

    private typealias Keyboard = Asked<Excludable<KeyboardTarget>>

    private static func element(of app: String?) -> Keyboard { .answered(.value(KeyboardTarget(hasElement: true, bundleID: app))) }

    /// What is answered to "which element has the keyboard", from now on. A key has the
    /// answer of the moment it is received: the recorder is told that much by what it
    /// asks, and the accessibility process is held to it by its own tests, which keep a
    /// reading waiting while the keyboard goes to another process.
    private final class Answer: Sendable {
        private let answer = Mutex(InputEventTests.element(of: "com.example.editor"))

        func withLock(_ change: (inout Keyboard) -> Void) { answer.withLock { change(&$0) } }
        var current: Keyboard { answer.withLock { $0 } }
    }

    /// Answers that are taken when they are asked for and given when the test says, in
    /// the order the test says: as the accessibility process's are, which answers a
    /// question some time after it was put.
    private final class Held<Answer: Sendable>: Sendable {
        private let waiting = Mutex<[@Sendable () -> Void]>([])

        /// - Parameter isLate: Whether the answer arrives too late, when the test gives it.
        func pending(_ value: Asked<Answer>, refusing isLate: (@Sendable () -> Bool)? = nil) -> Pending<Answer> {
            Pending(refusing: isLate) { give in waiting.withLock { $0.append { give(value) } } }
        }

        var count: Int { waiting.withLock { $0.count } }

        /// Gives the answer that was asked for as the `index`th.
        func give(_ index: Int) { waiting.withLock { $0[index] }() }
    }

    /// A recorder of input whose answers a test sets while it runs.
    private struct Routed {
        let library: Library
        let recorder: ActivityRecorder
        let input: InputEventRecorder
        let keyboard: Answer
        /// The app in front, from now on.
        let front: Front
        let clock: TestClock
        /// The answers about keys and about presses that wait for the test, when it holds them.
        let keys: Held<Excludable<KeyboardTarget>>
        let presses: Held<Excludable<InputElement>>

        func values() async throws -> [[String: Any]] {
            await input.endTyping().value
            await recorder.drain()
            return try await library.events(from: .distantPast, to: .distantFuture).map {
                try #require(JSONSerialization.jsonObject(with: Data($0.value.utf8)) as? [String: Any])
            }
        }
    }

    private final class Front: Sendable {
        private let app: Mutex<String?>

        init(_ app: String?) { self.app = Mutex(app) }
        var current: String? {
            get { app.withLock { $0 } }
            set { app.withLock { $0 = newValue } }
        }
    }

    /// What is under a press in the editor.
    private static let inEditor = Asked.answered(Excludable.value(InputElement(
        role: "AXTextArea", subrole: nil, title: nil, identifier: nil, bundleID: "com.example.editor", applicationName: "Editor", window: nil
    )))

    /// - Parameters:
    ///   - holds: Whether the answers wait for the test to give them.
    ///   - press: What a held answer about a press says when the test gives it: an
    ///     excluded app's element, unless the test names another.
    private func makeRouted(
        front: String? = "com.example.editor", excluding excluded: Set<String> = ["com.example.vault"], holds: Bool = false,
        press: Asked<Excludable<InputElement>> = .answered(.excluded),
        maximumRunLength: Int = InputEventRecorder.maximumRunLength
    ) async throws -> Routed {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        recorder.configure(isPaused: false, excludedBundleIDs: excluded)
        await recorder.drain()
        let (keyboard, keys, presses) = (Answer(), Held<Excludable<KeyboardTarget>>(), Held<Excludable<InputElement>>())
        let (front, clock) = (Front(front), TestClock())
        let processes: [pid_t] = excluded.isEmpty ? [] : [InputContext.testExcludedProcess]
        let context = InputContext(
            frontBundleID: { front.current }, isSecureInputOn: { false }, excludedProcesses: { $0 == .none ? [] : [InputContext.testExcludedProcess] },
            keyboard: { given, isLate in
                // Each question names the processes of the apps excluded when its key was received.
                #expect(given == processes)
                return holds ? keys.pending(keyboard.current, refusing: isLate) : Pending(keyboard.current)
            },
            element: { _, given, isLate in
                #expect(given == processes)
                return holds ? presses.pending(press, refusing: isLate) : Pending(.unanswered)
            }
        )
        return Routed(
            library: library, recorder: recorder, input: InputEventRecorder(log: recorder, context: context, clock: clock, maximumRunLength: maximumRunLength), keyboard: keyboard,
            front: front, clock: clock, keys: keys, presses: presses
        )
    }

    private static let shortcut = InputEvent.keyDown(characters: "c", name: "c", keyCode: UInt16(kVK_ANSI_C), modifiers: [.command], isRepeat: false)

    /// Every typed key belongs to the app of the element that has the keyboard when it is
    /// typed, also when that app is not in front: a panel that takes keys without coming
    /// forward. Nothing ends the typing here but the keys' own answers: the text is cut
    /// where the app changes.
    @Test(.timeLimit(.minutes(1))) func typedTextIsCutWhereTheKeyboardGoesToAnotherApp() async throws {
        let routed = try await makeRouted()
        let answers: [(String, Keyboard)] = [
            ("a", Self.element(of: "com.example.editor")), ("b", Self.element(of: "com.example.editor")),
            // A panel of another app takes the keyboard while the editor stays in front.
            ("l", Self.element(of: "com.example.launcher")), ("m", Self.element(of: "com.example.launcher")),
            // An element whose process names no app: the keys are kept, under no app.
            ("u", Self.element(of: nil)), ("v", Self.element(of: nil)),
            // No element is known to have the keyboard: the keys are of the app in front.
            ("f", .answered(.value(KeyboardTarget()))), ("g", Self.element(of: "com.example.editor")),
            ("n", Self.element(of: "com.example.launcher")),
        ]
        for (index, (character, answer)) in answers.enumerated() {
            routed.keyboard.withLock { $0 = answer }
            await routed.input.receive(key(character), at: start.addingTimeInterval(Double(index) * 0.1))?.value
        }
        let values = try await routed.values()
        #expect(values.map { $0["text"] as? String } == ["ab", "lm", "uv", "fg", "n"])
        #expect(values.map { $0["bundleID"] as? String } == ["com.example.editor", "com.example.launcher", nil, "com.example.editor", "com.example.launcher"])
    }

    private static let sentence = "the quick brown fox jumps over the lazy dog and runs far away over the hills to the sea "

    /// What can be typed around a key that is not kept: the two halves of a card number
    /// whose separator is the key, and a private key whose first line ends with it.
    private static let secrets = [
        ("card 4111 1111", "1111 1111 paid "),
        ("-----BEGIN PRIVATE KEY-----", "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7 -----END PRIVATE KEY----- "),
    ]

    /// A run of typing is what is typed from one end of typing to the next. When a typed
    /// key of a run is not kept, nothing of the run is stored, neither what was typed
    /// before the key nor what is typed after it: a key of an excluded app, a key typed
    /// into a password field, and a key without an answer, which may be either. So no
    /// part of a secret typed around such a key is stored, whatever the secret looks
    /// like. The run after it is stored whole.
    @Test(.timeLimit(.minutes(1)), arguments: 0..<4, 0..<2) func nothingOfARunOfTypingIsStoredWhenAKeyOfItIsNotKept(_ reason: Int, _ secret: Int) async throws {
        let notKept: Keyboard = [
            .answered(.excluded), Self.element(of: "com.example.vault"),
            .answered(.value(KeyboardTarget(isSecret: true, hasElement: true, bundleID: "com.example.editor"))), .unanswered,
        ][reason]
        let routed = try await makeRouted()
        let (before, after) = (Self.sentence + Self.secrets[secret].0, Self.secrets[secret].1 + Self.sentence)
        // Whole, the same text is found as a secret and replaced.
        #expect(SecretRedactor.redact(before + " " + after).contains(SecretRedactor.marker))
        // Nothing ends the typing: each key follows the one before within the pause.
        let middle = Double(before.count) * 0.1
        await type(before, into: routed.input)
        routed.keyboard.withLock { $0 = notKept }
        await routed.input.receive(key(" "), at: start.addingTimeInterval(middle))?.value
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.editor") }
        await type(after, into: routed.input, from: middle + 0.1)
        // A key press ends the run.
        let end = middle + 0.1 + Double(after.count) * 0.1
        await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(end))?.value
        await type(Self.sentence, into: routed.input, from: end + 0.1)
        #expect(try await routed.values().compactMap { $0["text"] as? String } == [Self.sentence])
    }

    /// Nothing of a run is stored before its end. When the keyboard goes to another app,
    /// what was typed in the first is held until the run ends, so a key that is not kept
    /// right after the change takes with it what was typed before the change too: the
    /// first half of a card number is not stored where its second half follows a key
    /// without an answer. Nor is it stored when every key has its answer: the two halves
    /// would be two events, each checked for secrets alone, and the card number is in the
    /// run they make together.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func nothingOfARunIsStoredBeforeItsEnd(isWhole: Bool) async throws {
        let routed = try await makeRouted()
        await type("card 4111 1111", into: routed.input)
        routed.front.current = "com.example.launcher"
        routed.keyboard.withLock { $0 = isWhole ? Self.element(of: "com.example.launcher") : .unanswered }
        await routed.input.receive(key(" "), at: start.addingTimeInterval(2))?.value
        // The typing in the first app is not stored yet, whatever the answer was.
        await routed.recorder.drain()
        #expect(try await routed.library.events(from: .distantPast, to: .distantFuture).isEmpty)
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.launcher") }
        await type("1111 1111", into: routed.input, from: 2.1)
        let values = try await routed.values()
        #expect(values.isEmpty)
    }

    /// A secret divided between the events of one run is in none of them: a card number
    /// whose middle space went to an element of no known app is three events. The text of
    /// the run, joined as it was typed, holds the secret, so nothing of the run is stored.
    /// A run of several events without a secret is stored, each event under its app.
    @Test(.timeLimit(.minutes(1))) func aSecretDividedBetweenTheEventsOfARunIsNotStored() async throws {
        let routed = try await makeRouted()
        func type(_ parts: [String], from offset: TimeInterval) async {
            for (index, part) in parts.enumerated() {
                routed.keyboard.withLock { $0 = Self.element(of: index == 1 ? nil : "com.example.editor") }
                await self.type(part, into: routed.input, from: offset + Double(index))
            }
            await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(offset + 2.9))?.value
        }
        await type(["4111 1111", " ", "1111 1111"], from: 0)
        await type(["ab", " ", "cd"], from: 10)
        let values = try await routed.values().filter { $0["keys"] == nil }
        #expect(values.map { $0["text"] as? String } == ["ab", " ", "cd"])
        #expect(values.map { $0["bundleID"] as? String } == ["com.example.editor", nil, "com.example.editor"])
    }

    /// The events of a run are stored together or not at all: when the library cannot
    /// store one of them, none of the others is stored.
    @Test(.timeLimit(.minutes(1))) func theEventsOfARunAreStoredTogether() async throws {
        let routed = try await makeRouted()
        let database = try SQLiteDatabase.beside(routed.library)
        try database.execute("CREATE TRIGGER stop BEFORE INSERT ON event WHEN NEW.value LIKE '%launcher%' BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        await type("ab", into: routed.input)
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.launcher") }
        await type("lm", into: routed.input, from: 1)
        await routed.input.endTyping().value
        await routed.recorder.drain()
        #expect(try await routed.library.events(from: .distantPast, to: .distantFuture).isEmpty)
    }

    /// A pause of recording ends the run in which events were left out. What is typed
    /// after recording is on again, also at once, is another run and is stored.
    @Test(.timeLimit(.minutes(1))) func whatIsTypedAfterAPauseDoesNotGoOnFromEventsLeftOut() async throws {
        let routed = try await makeRouted(holds: true)
        var taken: [Task<Void, Never>] = []
        for index in 0..<(InputEventRecorder.maximumWaitingCount + 4) {
            if let task = await routed.input.receive(key("w"), at: start.addingTimeInterval(Double(index) * 0.001)) { taken.append(task) }
        }
        #expect(taken.count == InputEventRecorder.maximumWaitingCount)
        for isPaused in [true, false] {
            routed.recorder.configure(isPaused: isPaused, excludedBundleIDs: ["com.example.vault"])
            routed.input.configure(routed.recorder.configuration)
        }
        for task in taken { await task.value }
        let typed = await routed.input.receive(key("n"), at: start.addingTimeInterval(0.5))
        routed.keys.give(routed.keys.count - 1)
        await typed?.value
        #expect(try await routed.values().compactMap { $0["text"] as? String } == ["n"])
    }

    /// A run ends at a key press and at a pause in typing, also a run of which nothing is
    /// stored: what is typed after either is another run and is stored. A run that
    /// nothing follows is written when the pause is over.
    @Test(.timeLimit(.minutes(1))) func aRunOfTypingEndsAtAKeyPressAndAtAPause() async throws {
        let routed = try await makeRouted()
        func loseAKey(at offset: TimeInterval) async {
            routed.keyboard.withLock { $0 = .unanswered }
            await routed.input.receive(key("x"), at: start.addingTimeInterval(offset))?.value
            routed.keyboard.withLock { $0 = Self.element(of: "com.example.editor") }
        }
        // In the run of the key that is not kept: not stored.
        await loseAKey(at: 0)
        await type("soon", into: routed.input, from: 0.1)
        await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(1))?.value
        await type("after a key press", into: routed.input, from: 1.1)
        await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(3))?.value
        // Less than the pause after a key that is not kept: the same run. The pause
        // after it: another run.
        await loseAKey(at: 4)
        await type("too soon", into: routed.input, from: 6.5)
        await type("after a pause", into: routed.input, from: 10.5)
        // Nothing follows. The pause itself writes the run.
        await routed.clock.advance(by: .seconds(3))
        var stored: [String] = []
        for _ in 0..<2000 where stored.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
            await routed.recorder.drain()
            stored = try await routed.library.events(from: .distantPast, to: .distantFuture).compactMap(text(of:))
        }
        #expect(stored == ["after a key press", "after a pause"])
    }

    /// A pause is counted between the times the keys were received, not the times their
    /// answers came. The answer of a key that is not kept comes late, after a key typed
    /// ten seconds later was received: the later key is of another run and is stored.
    @Test(.timeLimit(.minutes(1))) func aPauseIsCountedBetweenTheTimesTheKeysWereReceived() async throws {
        let routed = try await makeRouted(holds: true)
        routed.keyboard.withLock { $0 = .unanswered }
        let first = await routed.input.receive(key("a"), at: start)
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.editor") }
        let second = await routed.input.receive(key("b"), at: start.addingTimeInterval(10))
        routed.keys.give(1)
        routed.keys.give(0)
        await first?.value
        await second?.value
        #expect(try await routed.values().compactMap { $0["text"] as? String } == ["b"])
    }

    /// A run holds a limited number of typed keys, characters and deletions. A run with
    /// more is not stored, no part of it: a run is written whole at its end or not at
    /// all. The run after it is stored.
    /// The bound counts keys: a key that gives several characters is one.
    @Test(.timeLimit(.minutes(1)), arguments: ["a", "e\u{301}x", "\u{7F}"]) func aRunOfMoreKeysThanItMayHoldIsNotStored(typing characters: String) async throws {
        let deletes = characters == "\u{7F}"
        let routed = try await makeRouted(maximumRunLength: 20)
        func type(_ count: Int, from offset: TimeInterval) async {
            for index in 0..<count {
                // Deletions with nothing typed before them are held one by one too,
                // under each app in turn.
                if deletes { routed.keyboard.withLock { $0 = Self.element(of: index.isMultiple(of: 2) ? "com.example.editor" : "com.example.launcher") } }
                await routed.input.receive(deletes ? key(characters, code: kVK_Delete) : key(characters), at: start.addingTimeInterval(offset + Double(index) * 0.01))?.value
            }
        }
        // As many as a run may hold: stored.
        await type(20, from: 0)
        await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(1))?.value
        // One more: nothing of the run is stored, before its end or at it.
        await type(21, from: 2)
        await routed.recorder.drain()
        let stored = try await routed.library.events(from: .distantPast, to: .distantFuture).filter { $0.kind == InputEventRecorder.typedTextKind }.count
        await type(5, from: 3)
        await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(4))?.value
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.editor") }
        await routed.input.receive(key("b"), at: start.addingTimeInterval(5))?.value
        let values = try await routed.values().filter { $0["keys"] == nil }
        #expect(values.count == stored + 1 && values.last?["text"] as? String == "b")
        if deletes {
            #expect(stored == 20 && values.dropLast().allSatisfy { $0["deletedBefore"] as? Int == 1 })
        } else {
            #expect(stored == 1 && values.first?["text"] as? String == String(repeating: characters, count: 20))
        }
    }

    /// A key received just before a pause in typing is over can come to the queue after
    /// the item that ends the run at the pause. The item carries the number of the key
    /// whose turn set the timer, and each key has its number before anything else is done
    /// for it; so the item leaves the run to a key received after its own. Here the first
    /// thing asked for the second key, the app in front, takes long. Meanwhile the answer
    /// of the first key comes, the first key is handled and its timer set, and the pause
    /// is over. The second key has no answer, so nothing of the run is stored, not the
    /// first key either.
    @Test(.timeLimit(.minutes(1))) func aKeyReceivedBeforeAPauseIsOverBelongsToTheRun() async throws {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        let clock = TestClock()
        let isSecond = Mutex(false)
        let first = Held<Excludable<KeyboardTarget>>()
        let context = InputContext(
            frontBundleID: {
                if isSecond.withLock({ $0 }) {
                    // The first key's answer comes; its turn sets the timer of the pause.
                    first.give(0)
                    Thread.sleep(forTimeInterval: 0.3)
                    // The pause ends, and its item has the time to be handled.
                    clock.advance(to: clock.now.advanced(by: .seconds(3)))
                    Thread.sleep(forTimeInterval: 0.3)
                }
                return "com.example.editor"
            },
            isSecureInputOn: { false }, excludedProcesses: { _ in [] },
            keyboard: { _, _ in isSecond.withLock { $0 } ? Pending(.unanswered) : first.pending(Self.element(of: "com.example.editor")) },
            element: { _, _, _ in Pending(.unanswered) }
        )
        let input = InputEventRecorder(log: recorder, context: context, clock: clock)
        let one = await input.receive(key("a"), at: start)
        isSecond.withLock { $0 = true }
        let two = await input.receive(key("b"), at: start.addingTimeInterval(2.99))
        await one?.value
        await two?.value
        await recorder.drain()
        #expect(try await library.events(from: .distantPast, to: .distantFuture).isEmpty)
        await input.endTyping().value
        await recorder.drain()
        #expect(try await library.events(from: .distantPast, to: .distantFuture).isEmpty)
    }

    /// An answer that comes later than the limit after its event is none: it would tell
    /// who has the keyboard, or what is at the place, some time after the event. A press
    /// is then of no known app, and a typed key is not kept. An answer within the limit counts.
    @Test(.timeLimit(.minutes(1))) func anAnswerThatComesLateIsNone() async throws {
        let routed = try await makeRouted(holds: true)
        let press = await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)
        await routed.clock.advance(by: InputEventRecorder.answerLimit)
        // The limit's own task gives "no answer" in a turn of its own: the handler ends by it.
        await press?.value
        routed.presses.give(0)
        let late = await routed.input.receive(key("a"), at: start.addingTimeInterval(1))
        await routed.clock.advance(by: InputEventRecorder.answerLimit)
        await late?.value
        routed.keys.give(0)
        let shortcut = await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(2))
        routed.keys.give(1)
        await shortcut?.value
        let soon = await routed.input.receive(key("b"), at: start.addingTimeInterval(3))
        routed.keys.give(2)
        await soon?.value
        let values = try await routed.values()
        #expect(values.map { ($0["text"] ?? $0["keys"] ?? $0["button"]) as? String } == ["left", "⌘C", "b"])
        #expect(values.map { $0["bundleID"] as? String } == [nil, "com.example.editor", "com.example.editor"])
    }

    /// An answer is too late by the time it arrives at, counted from the moment its event
    /// was received, and not by the task that ends the wait: here the time passes and
    /// nothing that sleeps, or begins to sleep after, is woken, so that task never ends
    /// the wait, whenever it starts. The answers name an allowed app; they are not used.
    @Test(.timeLimit(.minutes(1))) func anAnswerAfterItsTimeIsNoneBeforeTheWaitIsEnded() async throws {
        let routed = try await makeRouted(holds: true, press: Self.inEditor)
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.editor") }
        let press = await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)
        let typed = await routed.input.receive(key("a"), at: start.addingTimeInterval(1))
        routed.clock.pass(InputEventRecorder.answerLimit)
        routed.presses.give(0)
        routed.keys.give(0)
        await press?.value
        await typed?.value
        let values = try await routed.values()
        #expect(values.count == 1 && values.first?["button"] as? String == "left")
        #expect(values.allSatisfy { $0["bundleID"] == nil && $0["target"] == nil })
        // The tasks that end the waits are let go.
        await routed.clock.advance(by: InputEventRecorder.answerLimit)
    }

    /// An answer that arrived in time is the answer, however late it is taken: here the
    /// second press's answer, an excluded app, arrives at once, and its turn comes only
    /// after its time, behind a press whose answer is late. The second press is not stored.
    @Test(.timeLimit(.minutes(1))) func anAnswerThatArrivedInTimeStaysWhenItIsTakenLate() async throws {
        let routed = try await makeRouted(holds: true)
        let first = await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)
        let second = await routed.input.receive(.mouseDown(button: .right, location: .zero, clickCount: 1, modifiers: []), at: start.addingTimeInterval(1))
        routed.presses.give(1)
        routed.clock.pass(InputEventRecorder.answerLimit)
        routed.presses.give(0)
        await first?.value
        await second?.value
        let values = try await routed.values()
        #expect(values.count == 1 && values.first?["button"] as? String == "left")
        // The tasks that end the waits are let go.
        await routed.clock.advance(by: InputEventRecorder.answerLimit)
    }

    /// A typed key left out because too many events waited belongs to the run it was
    /// typed in. When that run is ended by a change of the excluded apps, or by typed
    /// text turned off and on again, the next run begins whole: the key left out is not
    /// carried into it.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aKeyLeftOutIsNotCarriedIntoTheNextRun(turnsTypedTextOff: Bool) async throws {
        let routed = try await makeRouted(holds: true)
        // The recorder of input knows the choices from the start, as in the app.
        routed.input.configure(routed.recorder.configuration)
        var taken = [try #require(await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start))]
        for index in 1...InputEventRecorder.maximumWaitingCount {
            if let task = await routed.input.receive(key("x"), at: start.addingTimeInterval(Double(index) * 0.001)) { taken.append(task) }
        }
        // The last key was over the limit.
        #expect(taken.count == InputEventRecorder.maximumWaitingCount)
        if turnsTypedTextOff {
            for turnedOff: Set<RecordingSwitch> in [[.typedText], []] {
                routed.recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.vault"], turnedOff: turnedOff)
                routed.input.configure(routed.recorder.configuration)
            }
        } else {
            routed.recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.vault", "com.example.other"])
            routed.input.configure(routed.recorder.configuration)
        }
        routed.presses.give(0)
        for index in 0..<routed.keys.count { routed.keys.give(index) }
        for task in taken { await task.value }
        // Less than 3 s after the key left out: a new run all the same.
        let first = await routed.input.receive(key("a"), at: start.addingTimeInterval(1))
        let second = await routed.input.receive(key("b"), at: start.addingTimeInterval(1.1))
        for index in 0..<routed.keys.count { routed.keys.give(index) }
        await first?.value
        await second?.value
        #expect(try await routed.values().compactMap { $0["text"] as? String } == ["ab"])
    }

    /// A press without an answer, here one whose question is given up at a pause of
    /// recording, follows the rule of a key press without an answer: it is recorded with
    /// no app and without what was under it, never as the press of the app in front; and
    /// not at all when the app in front was an excluded one.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aPressWithoutAnAnswerIsOfNoApp(isFrontExcluded: Bool) async throws {
        let routed = try await makeRouted(front: isFrontExcluded ? "com.example.vault" : "com.example.editor", holds: true)
        let press = await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)
        for isPaused in [true, false] {
            routed.recorder.configure(isPaused: isPaused, excludedBundleIDs: ["com.example.vault"])
            routed.input.configure(routed.recorder.configuration)
        }
        await press?.value
        // The answer that comes after says an excluded app's element was there.
        routed.presses.give(0)
        let values = try await routed.values()
        #expect(values.count == (isFrontExcluded ? 0 : 1))
        #expect(values.allSatisfy { $0["button"] as? String == "left" && $0["bundleID"] == nil && $0["target"] == nil })
    }

    /// Events left out because too many waited take nothing from the typing when no
    /// typed key is among them: presses and releases left out do not make a run not whole.
    @Test(.timeLimit(.minutes(1))) func eventsLeftOutThatAreNoTypedKeysLeaveTheTypingWhole() async throws {
        let routed = try await makeRouted(holds: true)
        var taken = [try #require(await routed.input.receive(key("a"), at: start))]
        for index in 1..<(InputEventRecorder.maximumWaitingCount + 5) {
            if let task = await routed.input.receive(.mouseUp(button: .left, location: .zero), at: start.addingTimeInterval(Double(index) * 0.001)) { taken.append(task) }
        }
        #expect(taken.count == InputEventRecorder.maximumWaitingCount)
        routed.keys.give(0)
        for task in taken { await task.value }
        let second = await routed.input.receive(key("b"), at: start.addingTimeInterval(1))
        routed.keys.give(1)
        await second?.value
        #expect(try await routed.values().compactMap { $0["text"] as? String } == ["ab"])
    }

    /// A handler that waits for an answer when recording is paused stops waiting, and the
    /// events behind it are not held up until the answer comes or its time is over. Its
    /// event is handled as one without an answer: a typed key is not kept, and a press,
    /// which was made while recording was on, is recorded without what was under it.
    @Test(.timeLimit(.minutes(1))) func aKeyThatIsNoLongerRecordedDoesNotWaitForItsAnswer() async throws {
        let routed = try await makeRouted(holds: true)
        let typed = try #require(await routed.input.receive(key("a"), at: start))
        let pressed = try #require(await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start.addingTimeInterval(1)))
        #expect(routed.keys.count == 1 && routed.presses.count == 1)
        routed.recorder.configure(isPaused: true, excludedBundleIDs: ["com.example.vault"])
        routed.input.configure(routed.recorder.configuration)
        // No answer is given: the handlers end all the same.
        await typed.value
        await pressed.value
        routed.recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.vault"])
        routed.input.configure(routed.recorder.configuration)
        // An answer that comes late changes nothing.
        routed.keys.give(0)
        routed.presses.give(0)
        let later = await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(2))
        routed.keys.give(1)
        await later?.value
        #expect(try await routed.values().map { ($0["text"] ?? $0["keys"] ?? $0["button"]) as? String } == ["left", "⌘C"])
    }

    /// The question about the keyboard is put when a key is received, not when its turn
    /// comes, and each answer is joined to its own key, in whatever order the answers
    /// come. A press whose answer is slow holds the keys behind it; meanwhile an excluded
    /// app's panel and then a launcher's have the keyboard, and at last the editor under
    /// them. The answers come last first. The keys are the panels' all the same, and the
    /// records keep the order of the events.
    @Test(.timeLimit(.minutes(1))) func aKeyIsAskedAboutWhenItIsReceived() async throws {
        let routed = try await makeRouted(holds: true, press: Self.inEditor)
        var tasks = [await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)]
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.vault") }
        tasks.append(await routed.input.receive(key("s"), at: start.addingTimeInterval(1)))
        tasks.append(await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(2)))
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.launcher") }
        tasks.append(await routed.input.receive(key("l"), at: start.addingTimeInterval(3)))
        tasks.append(await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(4)))
        // Every question was put in the turn that received its event, while the press waits.
        #expect(routed.presses.count == 1 && routed.keys.count == 4)
        // The panels are gone; the editor under them has the keyboard when the keys are handled.
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.editor") }
        for index in (0..<4).reversed() { routed.keys.give(index) }
        routed.presses.give(0)
        for task in tasks { await task?.value }
        let values = try await routed.values()
        #expect(values.map { ($0["text"] ?? $0["keys"] ?? $0["button"]) as? String } == ["left", "l", "⌘C"])
        #expect(values.map { $0["bundleID"] as? String } == ["com.example.editor", "com.example.launcher", "com.example.launcher"])
    }

    /// The app in front does not decide whose a key is while an element is known to have
    /// the keyboard: an allowed panel over an excluded app keeps its keys. Only when no
    /// element is known, or nothing is answered, is a key the excluded app's in front.
    @Test(.timeLimit(.minutes(1))) func anAllowedPanelOverAnExcludedAppKeepsItsKeys() async throws {
        let routed = try await makeRouted(front: "com.example.vault")
        for (index, answer) in [Self.element(of: "com.example.launcher"), .answered(.value(KeyboardTarget())), .unanswered].enumerated() {
            routed.keyboard.withLock { $0 = answer }
            await routed.input.receive(key("l"), at: start.addingTimeInterval(Double(index)))?.value
            await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(Double(index) + 0.5))?.value
        }
        let values = try await routed.values()
        #expect(values.map { ($0["text"] ?? $0["keys"]) as? String } == ["l", "⌘C"])
        #expect(values.allSatisfy { $0["bundleID"] as? String == "com.example.launcher" })
    }

    @Test(.timeLimit(.minutes(1))) func nothingTypedIsKeptWhileEntryIsSecure() async throws {
        let log = try await makeLog(isSecureEntry: true)
        await type("hunter2", into: log.input)
        await log.input.endTyping().value
        #expect(try await log.events().isEmpty)
    }

    /// The system's secure input is looked at for each key. When it comes on in the
    /// middle of typing, nothing of that run of typing is stored, and no question is put
    /// about a key typed while it is on. The run after it is stored.
    @Test(.timeLimit(.minutes(1))) func nothingTypedIsKeptOnceSecureInputComesOn() async throws {
        let isOn = Mutex(false)
        let asked = Mutex(0)
        let log = try await makeLog(isSecureInputOn: { isOn.withLock { $0 } }, keyboard: {
            asked.withLock { $0 += 1 }
            return .answered(.value(KeyboardTarget()))
        })
        let before = Self.sentence + "user"
        let middle = Double(before.count) * 0.1
        await type(before, into: log.input)
        isOn.withLock { $0 = true }
        await type("hunter2", into: log.input, from: middle)
        isOn.withLock { $0 = false }
        await type("after", into: log.input, from: middle + 1)
        await log.input.receive(Self.shortcut, at: start.addingTimeInterval(middle + 2))?.value
        await type("later", into: log.input, from: middle + 3)
        await log.input.endTyping().value
        #expect(try await log.events().compactMap(text(of:)) == ["later"])
        // Each key that may be kept is asked about; a key typed while secure input is on is not.
        #expect(asked.withLock { $0 } == before.count + 5 + 1 + 5)
    }

    /// The events that wait behind a question without an answer are limited: those over
    /// the limit are left out, and events are taken again once fewer wait. Typed keys may
    /// be among those left out, so nothing of the run of typing is stored, neither what
    /// was typed before them nor what is typed after them until the run ends. The press
    /// ends there too: a release after it is not joined to a press before it.
    @Test(.timeLimit(.minutes(1))) func theEventsThatWaitAreLimited() async throws {
        let routed = try await makeRouted(holds: true, press: Self.inEditor)
        // The first press waits for its answer, and what comes behind it waits for the press.
        var taken = [try #require(await routed.input.receive(.mouseDown(button: .right, location: .zero, clickCount: 1, modifiers: []), at: start))]
        // A press of the other button stays held: nothing releases it before the gap.
        taken.append(try #require(await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)))
        let typed = String(repeating: "word ", count: 80)
        // The keys left out go on for a second after the first of them.
        for (index, character) in typed.enumerated() {
            let offset = index < 300 ? Double(index) * 0.001 : 0.3 + Double(index - 300) * 0.007
            if let task = await routed.input.receive(key(String(character)), at: start.addingTimeInterval(offset)) { taken.append(task) }
        }
        #expect(taken.count == InputEventRecorder.maximumWaitingCount)
        // A key over the limit is asked nothing about.
        #expect(routed.keys.count == InputEventRecorder.maximumWaitingCount - 2)
        for index in 0..<2 { routed.presses.give(index) }
        for index in 0..<routed.keys.count { routed.keys.give(index) }
        for task in taken { await task.value }
        // Nothing ends the typing between the keys before those left out and the keys
        // after them: they are one run. The pause is counted from the last key left
        // out: the keys after them come more than 3 s after the first one left out and
        // less than 3 s after the last.
        let after = Self.sentence + "after"
        for (index, character) in after.enumerated() {
            let task = await routed.input.receive(key(String(character)), at: start.addingTimeInterval(3.4 + Double(index) * 0.001))
            routed.keys.give(routed.keys.count - 1)
            await task?.value
        }
        await routed.input.receive(.mouseUp(button: .left, location: CGPoint(x: 500, y: 500)), at: start.addingTimeInterval(20))?.value
        // A key press ends the run, and what is typed after it is stored.
        let press = await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(21))
        routed.keys.give(routed.keys.count - 1)
        await press?.value
        for (index, character) in "later".enumerated() {
            let task = await routed.input.receive(key(String(character)), at: start.addingTimeInterval(22 + Double(index) * 0.001))
            routed.keys.give(routed.keys.count - 1)
            await task?.value
        }
        let values = try await routed.values()
        #expect(values.compactMap { $0["text"] as? String } == ["later"])
        // Both presses are stored, and the release after the gap makes no drag of the one
        // that was held.
        #expect(values.filter { $0["clickCount"] != nil }.count == 2)
        #expect(!values.contains { $0["toX"] != nil })
    }

    /// A copy is of the app that was in front in the turn of the main thread that received
    /// it, whatever comes to the front right after. A press whose place tells nothing is
    /// of no app: not of the app in front then, and not of the one in front later.
    @MainActor @Test(.timeLimit(.minutes(1))) func aCopyBelongsToTheAppInFrontWhenReceived() async throws {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        let front = Mutex("com.example.first")
        let context = InputContext.answering(frontBundleID: { front.withLock { $0 } })
        let input = InputEventRecorder(log: recorder, context: context, clock: TestClock())
        let press = try #require(input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start))
        let copy = try #require(input.receive(.clipboard(types: ["public.utf8-plain-text"], text: "copied", files: []), at: start.addingTimeInterval(1)))
        // Another app comes to the front at once, in the same turn: nothing was waited for.
        front.withLock { $0 = "com.example.second" }
        await press.value
        await copy.value
        await recorder.drain()
        let events = try await library.events(from: .distantPast, to: .distantFuture)
        #expect(events.count == 2 && !events.contains { $0.value.contains("com.example.second") })
        #expect(events.map { $0.value.contains("com.example.first") } == [false, true])
    }

    /// The exclusions of the moment a press was received are given with the question about
    /// its place, and a press that is told to be in an excluded app is not recorded, also
    /// when another app is in front.
    @Test(.timeLimit(.minutes(1))) func aPressInAnExcludedAppIsNotRecorded() async throws {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.vault"])
        let given = Mutex<[[pid_t]]>([])
        let context = InputContext.answering(
            frontBundleID: { "com.example.editor" },
            element: { point, excluded in
                given.withLock { $0.append(excluded) }
                return point == .zero ? .answered(.excluded) : .unanswered
            }
        )
        let input = InputEventRecorder(log: recorder, context: context, clock: TestClock())
        await input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)?.value
        await input.receive(.mouseUp(button: .left, location: CGPoint(x: 80, y: 0)), at: start.addingTimeInterval(0.1))?.value
        await recorder.drain()
        #expect(try await library.events(from: .distantPast, to: .distantFuture).isEmpty)
        await input.receive(.mouseDown(button: .left, location: CGPoint(x: 5, y: 5), clickCount: 1, modifiers: []), at: start.addingTimeInterval(1))?.value
        await recorder.drain()
        #expect(try await library.events(from: .distantPast, to: .distantFuture).count == 1)
        #expect(given.withLock { $0 } == [[InputContext.testExcludedProcess], [InputContext.testExcludedProcess]])
    }

    /// A press on an element that was found, and whose process names no app, is stored
    /// with no app, as a key is: the app in front is not written as its app. A press where
    /// nothing was found, or where the request failed, is of no app either, and has no target.
    @Test(.timeLimit(.minutes(1))) func aPressOnAnElementOfNoKnownAppIsStoredWithNoApp() async throws {
        let log = try await makeLog(element: { $0 == .zero ? InputElement(role: "AXButton", subrole: nil, title: "Allow", identifier: nil, bundleID: nil, applicationName: nil, window: nil) : nil })
        await log.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)?.value
        await log.input.receive(.mouseDown(button: .left, location: CGPoint(x: 9, y: 9), clickCount: 1, modifiers: []), at: start.addingTimeInterval(1))?.value
        let values = try await log.events().map { try #require(JSONSerialization.jsonObject(with: Data($0.value.utf8)) as? [String: Any]) }
        #expect(values.count == 2 && values.allSatisfy { $0["bundleID"] == nil })
        #expect((values.first?["target"] as? [String: Any])?["title"] as? String == "Allow" && values.last?["target"] == nil)
    }

    @Test(.timeLimit(.minutes(1))) func typingIsOneEventWithDeletionsApplied() async throws {
        let log = try await makeLog()
        // A delete with nothing typed yet removes something that was there before.
        await log.input.receive(key("\u{7F}", code: kVK_Delete), at: start)?.value
        await type("helo", into: log.input)
        await log.input.receive(key("\u{7F}", code: kVK_Delete), at: start.addingTimeInterval(1))?.value
        await type("lo", into: log.input, from: 1.1)
        // A command ends the typing and is an event of its own.
        await log.input.receive(key("s", code: kVK_ANSI_S, modifiers: [.command]), at: start.addingTimeInterval(2))?.value
        await type("x", into: log.input, from: 3)
        await log.input.receive(key("\r", code: kVK_Return), at: start.addingTimeInterval(4))?.value

        let events = try await log.events()
        #expect(events.map(\.kind) == ["typedText", "keyPress", "typedText", "keyPress"])
        #expect(try text(of: events[0]) == "hello")
        #expect(events[0].value.contains("\"deletedBefore\":1"))
        #expect(events[0].date == start)
        #expect(events[1].value == #"{"bundleID":"com.example.editor","keyCode":1,"keys":"⌘S","modifiers":["command"]}"#)
        #expect(try text(of: events[2]) == "x")
        #expect(events[3].value == #"{"bundleID":"com.example.editor","keyCode":36,"keys":"↩"}"#)
    }

    /// A key press keeps the key and the modifiers by their identifiers beside how the
    /// system's menus show them.
    @Test(.timeLimit(.minutes(1))) func aKeyPressIsNamedAsTheMenusNameIt() async throws {
        let log = try await makeLog()
        await log.input.receive(.keyDown(characters: "\u{F702}", name: "\u{F702}", keyCode: UInt16(kVK_LeftArrow), modifiers: [.command], isRepeat: false), at: start)?.value
        await log.input.receive(.keyDown(characters: "\u{7F}", name: "\u{7F}", keyCode: UInt16(kVK_Delete), modifiers: [.command], isRepeat: false), at: start)?.value
        await log.input.receive(.keyDown(characters: "", name: "\u{F704}", keyCode: UInt16(kVK_F1), modifiers: [.control, .shift], isRepeat: false), at: start)?.value
        await log.input.receive(.keyDown(characters: " ", name: " ", keyCode: UInt16(kVK_Space), modifiers: [.command], isRepeat: false), at: start)?.value
        let events = try await log.events()
        #expect(events.map(\.value) == [
            #"{"bundleID":"com.example.editor","keyCode":123,"keys":"⌘←","modifiers":["command"]}"#,
            #"{"bundleID":"com.example.editor","keyCode":51,"keys":"⌘⌫","modifiers":["command"]}"#,
            #"{"bundleID":"com.example.editor","keyCode":122,"keys":"⌃⇧F1","modifiers":["control","shift"]}"#,
            #"{"bundleID":"com.example.editor","keyCode":49,"keys":"⌘␣","modifiers":["command"]}"#,
        ])
    }

    /// Key presses and clicks stored before keys had names and modifiers had identifiers get
    /// both when the library is opened.
    @Test(.timeLimit(.minutes(1))) func keysStoredBeforeGetTheirNames() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "unfinishedFramesWait", device: .current)
            try database.execute("INSERT INTO device (identifier, model) VALUES ('OLD', 'Test1,1')")
            for value in [
                "{\"keys\":\"⌘\u{F702}\"}", "{\"keys\":\"⌘\u{7F}\"}", "{\"keys\":\"⇧⌘\u{F70E}\"}", "{\"keys\":\"⌘ \"}", "{\"keys\":\"⌘S\"}",
            ] {
                try database.run("INSERT INTO event (kind, deviceID, date, value, source) VALUES ('keyPress', 1, 0, ?, 'test')", value)
            }
            try database.run(#"INSERT INTO event (kind, deviceID, date, value, source) VALUES ('click', 1, 1, '{"button":"left","clickCount":1,"modifiers":"⌥⌘"}', 'test')"#)
        }
        let library = try Library(location: location)
        let values = try await library.events(from: .distantPast, to: .distantFuture).map(\.value)
        #expect(values == [
            #"{"keys":"⌘←","modifiers":["command"]}"#,
            #"{"keys":"⌘⌫","modifiers":["command"]}"#,
            #"{"keys":"⇧⌘F11","modifiers":["shift","command"]}"#,
            #"{"keys":"⌘␣","modifiers":["command"]}"#,
            #"{"keys":"⌘S","modifiers":["command"]}"#,
            #"{"button":"left","clickCount":1,"modifiers":["option","command"]}"#,
        ])
    }

    /// A copy of files keeps each file's path beside its name; the description names the files,
    /// or the kind of what was copied in the system's words, never a type identifier.
    @Test(.timeLimit(.minutes(1))) @MainActor func aCopyIsDescribedInPlainWords() async throws {
        let log = try await makeLog()
        let files = [URL(filePath: "/Users/me/Report.pdf"), URL(filePath: "/Users/me/Notes.txt")]
        await log.input.receive(.clipboard(types: ["public.file-url", "public.utf8-plain-text"], text: nil, files: files), at: start)?.value
        await log.input.receive(.clipboard(types: ["public.png"], text: nil, files: []), at: start.addingTimeInterval(1))?.value
        let events = try await log.events()
        #expect(events[0].value.contains(#""files":[{"name":"Report.pdf","path":"/Users/me/Report.pdf"},{"name":"Notes.txt","path":"/Users/me/Notes.txt"}]"#))
        let library = log.library
        let description = MomentDescription(try await library.moment(at: start.addingTimeInterval(1)))
        #expect(description.actions.map(\.text).contains("Copied “Report.pdf” and 1 more file"))
        #expect(description.actions.map(\.text).contains("Copied: PNG image"))
        #expect(!description.actions.contains { ($0.detail ?? "").contains("public.") || $0.text.contains("public.") })
    }

    /// The pasteboard does not say who copied: a copy is of the one app that was in front
    /// while it was made, names none when several were, and is left out when one of them
    /// is excluded.
    @Test(.timeLimit(.minutes(1))) func aCopyIsOfTheAppsInFrontWhileItWasMade() async throws {
        let log = try await makeLog()
        log.recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.vault"], turnedOff: [])
        let types = ["public.utf8-plain-text"]
        await log.input.receive(.clipboard(types: types, text: "one", files: [], apps: ["com.example.notes"]), at: start)?.value
        await log.input.receive(.clipboard(types: types, text: "several", files: [], apps: ["com.example.notes", "com.example.mail"]), at: start.addingTimeInterval(1))?.value
        await log.input.receive(.clipboard(types: types, text: "secret", files: [], apps: ["com.example.Vault", "com.example.notes"]), at: start.addingTimeInterval(2))?.value
        let events = try await log.events()
        #expect(try events.map(text(of:)) == ["one", "several"])
        #expect(events[0].value.contains(#""bundleID":"com.example.notes""#))
        #expect(!events[1].value.contains("bundleID"))
    }

    @Test(.timeLimit(.minutes(1))) func secretsAreReplacedBeforeStoring() async throws {
        let log = try await makeLog()
        await type("card 4242 4242 4242 4242 ok", into: log.input)
        await log.input.endTyping().value
        await log.input.receive(.clipboard(types: ["public.utf8-plain-text"], text: "token ghp_abcdefghijklmnopqrstuvwxyz0123456789", files: []), at: start)?.value
        let events = try await log.events()
        #expect(try text(of: events[0]) == "card [redacted] ok")
        #expect(try text(of: events[1]) == "token [redacted]")
    }

    @Test func redactionLeavesOrdinaryTextAlone() {
        for ordinary in [
            "Meet at 10:30 on 2026-12-07, room 4", "https://example.com/a/long/path/to/some/page-with-many-words-in-it",
            "Order number 1234567890123456", "the-quick-brown-fox-jumps-over-the-lazy-dog-again",
        ] {
            #expect(SecretRedactor.redact(ordinary) == ordinary)
        }
        #expect(SecretRedactor.redact("key AKIAIOSFODNN7EXAMPLE1234 end") == "key [redacted] end")
        #expect(SecretRedactor.redact("x 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08 y") == "x [redacted] y")
        #expect(SecretRedactor.redact("-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----") == "[redacted]")
    }

    @Test(.timeLimit(.minutes(1))) func switchesAndExclusionsAreRespected() async throws {
        let log = try await makeLog(frontBundleID: "com.example.secret")
        // Typed text and the clipboard can each be switched off.
        log.recorder.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [.typedText, .clipboard])
        await type("unseen", into: log.input)
        await log.input.endTyping().value
        await log.input.receive(.clipboard(types: ["public.utf8-plain-text"], text: "unseen", files: []), at: start)?.value
        #expect(try await log.events().isEmpty)

        // Nothing of an excluded app is stored, whatever the kind.
        log.recorder.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [])
        log.recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.secret"])
        await type("unseen", into: log.input)
        await log.input.endTyping().value
        await log.input.receive(.mouseDown(button: .left, location: CGPoint(x: -5000, y: -5000), clickCount: 1, modifiers: []), at: start)?.value
        #expect(try await log.events().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aPressThatMovesIsADrag() async throws {
        let log = try await makeLog()
        let origin = CGPoint(x: -5000, y: -5000)
        await log.input.receive(.mouseDown(button: .left, location: origin, clickCount: 1, modifiers: [.option]), at: start)?.value
        await log.input.receive(.mouseUp(button: .left, location: CGPoint(x: -5000, y: -4998)), at: start.addingTimeInterval(0.1))?.value
        await log.input.receive(.mouseDown(button: .right, location: origin, clickCount: 1, modifiers: []), at: start.addingTimeInterval(1))?.value
        await log.input.receive(.mouseUp(button: .right, location: CGPoint(x: -4900, y: -5000)), at: start.addingTimeInterval(2))?.value
        let events = try await log.events()
        #expect(events.map(\.kind) == ["click", "click", "drag"])
        #expect(events[0].value.contains("\"modifiers\":[\"option\"]") && events[0].value.contains("\"button\":\"left\""))
        #expect(events[2].value.contains("\"toX\":-4900"))
    }
}

@Suite(.temporaryFolder) struct SelectionTests {
    @Test func aSelectionIsRecordedWithItsRole() throws {
        let reading = try #require(SelectionStateSource.reading(text: "the quarterly plan", role: "AXTextArea", subrole: nil, bundleID: "com.apple.TextEdit"))
        let value = try JSONDecoder().decode(SelectionStateSource.Value.self, from: Data(reading.value.utf8))
        #expect(value == .init(bundleID: "com.apple.TextEdit", text: "the quarterly plan", isTruncated: nil, role: "AXTextArea"))
        #expect(reading.bundleID == "com.apple.TextEdit")
    }

    @Test func nothingSelectedIsNoReading() {
        #expect(SelectionStateSource.reading(text: nil, role: "AXTextArea", subrole: nil, bundleID: nil) == nil)
        #expect(SelectionStateSource.reading(text: "", role: "AXTextArea", subrole: nil, bundleID: nil) == nil)
        #expect(SelectionStateSource.reading(text: " \n", role: "AXTextArea", subrole: nil, bundleID: nil) == nil)
    }

    @Test func aPasswordFieldIsLeftOut() {
        #expect(SelectionStateSource.reading(text: "hunter2", role: "AXTextField", subrole: "AXSecureTextField", bundleID: nil) == nil)
    }

    /// A selection that came cut can end in the start of a secret that is no longer long
    /// enough to be found. What is kept is a start of what the whole selection would give.
    @Test func aSelectionThatCameCutKeepsNoStartOfASecret() throws {
        let words = String(repeating: "word ", count: 20)
        let whole = words + "sk-abcdefghijklmnopqrstuvwxyz0123456789 and more"
        let cut = String(whole.prefix(words.count + 12))
        #expect(SecretRedactor.redact(cut).contains("sk-abcdefg"))
        let reading = try #require(SelectionStateSource.reading(text: cut, isCut: true, role: nil, subrole: nil, bundleID: nil))
        let value = try JSONDecoder().decode(SelectionStateSource.Value.self, from: Data(reading.value.utf8))
        #expect(!value.text.contains("sk-") && value.isTruncated == true)
        #expect(SecretRedactor.redact(whole).hasPrefix(value.text) && !value.text.isEmpty)
        // A secret that is whole and far enough from the cut is replaced, and the words
        // after it are kept.
        let long = whole + String(repeating: " word", count: 30)
        let kept = SecretRedactor.redactCut(long)
        #expect(kept.contains(SecretRedactor.marker + " and more word") && SecretRedactor.redact(long).hasPrefix(kept))
    }

    /// A token is found by what it mixes, and its only digit can be its last character: a
    /// cut just before it leaves letters that no pattern finds, however many. Nothing of
    /// a word that reached the cut is kept, in a selection or in a line of a window.
    @Test func nothingOfATokenThatReachedTheCutIsKept() throws {
        let words = String(repeating: "word ", count: 20)
        let token = String(repeating: "Ab", count: 40) + "7"
        #expect(SecretRedactor.redact(words + token) == words + SecretRedactor.marker)
        let cut = words + String(token.dropLast())
        #expect(SecretRedactor.redact(cut) == cut)
        #expect(SecretRedactor.redactCut(cut) == String(words.dropLast()))
        let reading = try #require(SelectionStateSource.reading(text: cut, isCut: true, role: nil, subrole: nil, bundleID: nil))
        let value = try JSONDecoder().decode(SelectionStateSource.Value.self, from: Data(reading.value.utf8))
        #expect(value.text == String(words.dropLast()) && value.isTruncated == true)
        // A line that is one long token: nothing is kept from it.
        #expect(SecretRedactor.redactCut(String(repeating: "Ab", count: 5000)).isEmpty)
        #expect(SecretRedactor.redactCut("TextArea: " + String(repeating: "Ab", count: 5000)) == "TextArea:")
        // A token that ends in digits is not kept as its letters.
        #expect(SecretRedactor.redactCut(words + String(repeating: "Ab", count: 20) + "1234 " + String(repeating: "x", count: 64)) == String(words.dropLast()))
    }

    /// A card number that the cut reached is kept at no position of the cut: not a group
    /// of it, also when the cut is after it and the margin reaches into it.
    @Test func noPartOfACardNumberAtTheCutIsKept() {
        let words = String(repeating: "word ", count: 30)
        for card in ["4111 1111 1111 1111", "4111-1111-1111-1111", "4111111111111111"] {
            let whole = words + card + " " + String(repeating: "after ", count: 20)
            #expect(SecretRedactor.redact(whole).contains(SecretRedactor.marker))
            for length in (words.count + 1)...whole.count {
                let kept = SecretRedactor.redactCut(String(whole.prefix(length)))
                #expect(!kept.contains("1"), "cut at \(length - words.count) of \(card)")
                #expect(SecretRedactor.redact(whole).hasPrefix(kept))
            }
        }
    }

    /// A private key that the cut reached: its first line cut inside leaves no key after
    /// it, and with its first line whole it is replaced to the end.
    @Test func aPrivateKeyAtTheCutIsReplacedOrLeftOut() {
        let words = String(repeating: "word ", count: 30)
        let header = "-----BEGIN RSA PRIVATE KEY-----"
        let key = header + "\n" + (0..<6).map { _ in "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj" }.joined(separator: "\n")
        let whole = words + key
        for length in (words.count + 1)...whole.count {
            let kept = SecretRedactor.redactCut(String(whole.prefix(length)))
            #expect(!kept.contains("MIIEv"), "cut at \(length - words.count)")
            #expect(words.hasPrefix(kept) || kept.hasPrefix(words))
        }
        #expect(SecretRedactor.redactCut(whole + "\n" + String(repeating: "x", count: 70)).hasSuffix(SecretRedactor.marker))
    }

    @Test func aLongSelectionIsCut() throws {
        let reading = try #require(SelectionStateSource.reading(text: String(repeating: "word ", count: 5000), role: nil, subrole: nil, bundleID: nil))
        let value = try JSONDecoder().decode(SelectionStateSource.Value.self, from: Data(reading.value.utf8))
        #expect(value.text.count == SelectionStateSource.maximumLength)
        #expect(value.isTruncated == true)
    }
}

/// A press over this app's own window, such as its menu bar item or its menus, is left out
/// before anything asks what is under it.
@Suite @MainActor struct OwnWindowTests {
    @Test func aDelayedKeyBelongsToTheIntervalWhenItWasPressed() throws {
        let monitor = InputEventMonitor()
        var choices = RecordingConfiguration()
        func configure(at uptime: TimeInterval, paused: Bool = false, text: Bool = true) {
            _ = choices.update(isPaused: paused, excludedBundleIDs: [], turnedOff: text ? [] : [.typedText], counterparts: { _ in [] })
            monitor.configure(choices, at: uptime)
        }
        func key(_ time: TimeInterval, command: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: command ? .command : [], timestamp: time,
                windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
            ))
        }
        configure(at: 1)
        #expect(try monitor.input(from: key(2)) != nil)
        configure(at: 3, text: false)
        #expect(try monitor.input(from: key(4)) == nil)
        guard case .keyDown("", "a", _, _, _) = monitor.input(from: try key(4, command: true)) else {
            Issue.record("The shortcut was lost or contained typed text")
            return
        }
        configure(at: 5)
        #expect(try monitor.input(from: key(4)) == nil)
        #expect(try monitor.input(from: key(5)) != nil)
        configure(at: 6, paused: true)
        #expect(try monitor.input(from: key(7, command: true)) == nil)
        configure(at: 8)
        #expect(try monitor.input(from: key(7)) == nil)
        #expect(try monitor.input(from: key(7, command: true)) == nil)
        #expect(try monitor.input(from: key(8)) != nil)
    }

    /// A press is where its event says, whatever the pointer does: an event that comes from
    /// a touch, or one handled late, need not be where the pointer is.
    @Test func aPressIsWhereItsEventSays() throws {
        let place = CGPoint(x: 1234, y: 567)
        let cgEvent = try #require(CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: place, mouseButton: .right))
        let event = try #require(NSEvent(cgEvent: cgEvent))
        let monitor = InputEventMonitor()
        monitor.configure(RecordingConfiguration(), at: 0)
        guard case .mouseDown(let button, let location, _, _) = monitor.input(from: event) else {
            Issue.record("Not a press")
            return
        }
        #expect(button == .right)
        #expect(location == place)
    }

    /// A press on one of the app's own windows is known as such: one the window server
    /// says is on top at the point, or one at the menu bar's level or higher that covers it,
    /// as the menu bar item's window does, which the window server does not report there.
    @Test func aWindowOfTheAppsIsKnownAsItsOwn() {
        typealias Window = InputEventMonitor.OwnWindow
        let point = NSPoint(x: 210, y: 210)
        let ordinary = Window(number: 7, isVisible: true, level: .normal, frame: NSRect(x: 200, y: 200, width: 40, height: 40))
        let menuBarItem = Window(number: 9, isVisible: true, level: .statusBar, frame: NSRect(x: 200, y: 200, width: 40, height: 24))
        // On top at the point.
        #expect(InputEventMonitor.isOwnWindow(at: point, topWindowNumber: 7, windows: [ordinary]))
        // Another app's window on top, over an ordinary window of the app.
        #expect(!InputEventMonitor.isOwnWindow(at: point, topWindowNumber: 40, windows: [ordinary]))
        // The menu bar item, which the window server does not report at its place.
        #expect(InputEventMonitor.isOwnWindow(at: point, topWindowNumber: 0, windows: [menuBarItem]))
        #expect(!InputEventMonitor.isOwnWindow(at: NSPoint(x: 300, y: 300), topWindowNumber: 0, windows: [menuBarItem]))
        let hidden = Window(number: 9, isVisible: false, level: .statusBar, frame: menuBarItem.frame)
        #expect(!InputEventMonitor.isOwnWindow(at: point, topWindowNumber: 0, windows: [hidden]))
    }
}
