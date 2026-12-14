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
        let context = InputContext(
            frontBundleID: { frontBundleID }, isSecureInputOn: isSecureInputOn,
            keyboard: { _ in keyboard?() ?? .answered(.value(KeyboardTarget(isSecret: isSecureEntry))) }, element: { point, _ in .value(element(point)) }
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

    /// What is answered to "which element has the keyboard", from now on.
    private final class Answer: Sendable {
        private let answer = Mutex(InputEventTests.element(of: "com.example.editor"))

        func withLock(_ change: (inout Keyboard) -> Void) { answer.withLock { change(&$0) } }
        var current: Keyboard { answer.withLock { $0 } }
    }

    /// A recorder of input whose answers a test sets while it runs.
    private struct Routed {
        let library: Library
        let recorder: ActivityRecorder
        let input: InputEventRecorder
        let keyboard: Answer
        /// Told each time that question is put.
        let asked: AsyncStream<Void>

        func values() async throws -> [[String: Any]] {
            await input.endTyping().value
            await recorder.drain()
            return try await library.events(from: .distantPast, to: .distantFuture).map {
                try #require(JSONSerialization.jsonObject(with: Data($0.value.utf8)) as? [String: Any])
            }
        }
    }

    /// - Parameter element: Answers what is under a press.
    private func makeRouted(
        front: String? = "com.example.editor", excluding excluded: Set<String> = ["com.example.vault"],
        element: @escaping @Sendable () async -> Excludable<InputElement?> = { .value(nil) }
    ) async throws -> Routed {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        recorder.configure(isPaused: false, excludedBundleIDs: excluded)
        await recorder.drain()
        let keyboard = Answer()
        let (asked, told) = AsyncStream.makeStream(of: Void.self)
        let context = InputContext(
            frontBundleID: { front }, isSecureInputOn: { false },
            keyboard: { apps in
                // Each question names the apps that were excluded when the key was received.
                #expect(excluded.allSatisfy { apps.isExcluded($0) })
                defer { told.yield() }
                return keyboard.current
            },
            element: { _, _ in await element() }
        )
        return Routed(library: library, recorder: recorder, input: InputEventRecorder(log: recorder, context: context, clock: TestClock()), keyboard: keyboard, asked: asked)
    }

    private static let shortcut = InputEvent.keyDown(characters: "c", name: "c", keyCode: UInt16(kVK_ANSI_C), modifiers: [.command], isRepeat: false)

    /// Every typed key belongs to the app of the element that has the keyboard when it is
    /// typed, also when that app is not in front: a panel that takes keys without coming
    /// forward. Nothing ends the typing here but the keys' own answers: the text is cut
    /// where the app changes, and what is kept ends at a key of an excluded app and at a
    /// key without an answer.
    @Test(.timeLimit(.minutes(1))) func typedTextIsCutWhereTheKeyboardGoesToAnotherApp() async throws {
        let routed = try await makeRouted()
        let answers: [(String, Keyboard)] = [
            ("a", Self.element(of: "com.example.editor")), ("b", Self.element(of: "com.example.editor")),
            // A panel of another app takes the keyboard while the editor stays in front.
            ("l", Self.element(of: "com.example.launcher")), ("m", Self.element(of: "com.example.launcher")),
            // The excluded app's panel: the accessibility process says so and reads nothing.
            ("s", .answered(.excluded)),
            ("n", Self.element(of: "com.example.launcher")),
            // The app is also left out when only its name tells that it is excluded.
            ("t", Self.element(of: "com.example.vault")),
            // An element whose process names no app: the keys are kept, under no app.
            ("u", Self.element(of: nil)), ("v", Self.element(of: nil)),
            // No element is known to have the keyboard: the keys are of the app in front.
            ("f", .answered(.value(KeyboardTarget()))),
            // A password field takes the keyboard without a click or a key that ends typing.
            ("p", .answered(.value(KeyboardTarget(isSecret: true, hasElement: true, bundleID: "com.example.editor")))),
            ("g", Self.element(of: "com.example.editor")),
            // No answer: the key may be a secret or an excluded app's. What is kept ends.
            ("x", .unanswered),
            ("h", Self.element(of: "com.example.editor")),
        ]
        for (index, (character, answer)) in answers.enumerated() {
            routed.keyboard.withLock { $0 = answer }
            await routed.input.receive(key(character), at: start.addingTimeInterval(Double(index) * 0.1))?.value
        }
        let values = try await routed.values()
        #expect(values.map { $0["text"] as? String } == ["ab", "lm", "n", "uv", "f", "g", "h"])
        #expect(values.map { $0["bundleID"] as? String } == [
            "com.example.editor", "com.example.launcher", "com.example.launcher", nil, "com.example.editor", "com.example.editor", "com.example.editor",
        ])
    }

    /// A key that does something is recorded under the app of the element that has the
    /// keyboard. Without an answer it is recorded with no app, never under this app and
    /// not under the app in front, which a panel's key is not.
    @Test(.timeLimit(.minutes(1))) func aKeyPressBelongsToTheAppThatHasTheKeyboard() async throws {
        let routed = try await makeRouted()
        let answers: [Keyboard] = [
            Self.element(of: "com.example.editor"), Self.element(of: "com.example.launcher"), .answered(.excluded), Self.element(of: "com.example.vault"),
            Self.element(of: nil), .answered(.value(KeyboardTarget())),
            .answered(.value(KeyboardTarget(isSecret: true, hasElement: true, bundleID: "com.example.editor"))), .unanswered,
        ]
        for (index, answer) in answers.enumerated() {
            routed.keyboard.withLock { $0 = answer }
            await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(Double(index)))?.value
        }
        let values = try await routed.values()
        #expect(values.allSatisfy { $0["keys"] as? String == "⌘C" })
        #expect(values.map { $0["bundleID"] as? String } == ["com.example.editor", "com.example.launcher", nil, "com.example.editor", "com.example.editor", nil])
        #expect(!values.contains { $0["bundleID"] as? String == Bundle.main.bundleIdentifier })
    }

    /// The question about the keyboard is put when a key is received, not when its turn
    /// comes. A press before it whose answer is slow holds the key back; meanwhile the
    /// panel that was typed in goes away and the app under it has the keyboard. The keys
    /// are the panel's all the same, and the records keep the order of the events.
    @Test(.timeLimit(.minutes(1))) func aKeyIsAskedAboutWhenItIsReceived() async throws {
        let held = TestSuspension()
        let routed = try await makeRouted(element: {
            await held.suspendOnce()
            return .value(nil)
        })
        let press = try #require(await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start))
        try await held.waitForArrival(during: press)
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.vault") }
        let secret = await routed.input.receive(key("s"), at: start.addingTimeInterval(1))
        let hidden = await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(2))
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.launcher") }
        // The questions of the keys so far were put, though the press still waits.
        var questions = routed.asked.makeAsyncIterator()
        for _ in 0..<2 { await questions.next() }
        let typed = await routed.input.receive(key("l"), at: start.addingTimeInterval(3))
        let pressed = await routed.input.receive(Self.shortcut, at: start.addingTimeInterval(4))
        for _ in 0..<2 { await questions.next() }
        // The panel is gone; the editor under it has the keyboard when the keys are handled.
        routed.keyboard.withLock { $0 = Self.element(of: "com.example.editor") }
        held.release()
        for task in [press, secret, hidden, typed, pressed] { await task?.value }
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
    /// middle of typing, what was typed before is written and what follows is not kept;
    /// no question is put about a key typed while it is on.
    @Test(.timeLimit(.minutes(1))) func nothingTypedIsKeptOnceSecureInputComesOn() async throws {
        let isOn = Mutex(false)
        let asked = Mutex(0)
        let log = try await makeLog(isSecureInputOn: { isOn.withLock { $0 } }, keyboard: {
            asked.withLock { $0 += 1 }
            return .answered(.value(KeyboardTarget()))
        })
        await type("user", into: log.input)
        isOn.withLock { $0 = true }
        await type("hunter2", into: log.input, from: 1)
        isOn.withLock { $0 = false }
        await type("after", into: log.input, from: 2)
        await log.input.endTyping().value
        #expect(try await log.events().compactMap(text(of:)) == ["user", "after"])
        // Each key that may be kept is asked about; a key typed while secure input is on is not.
        #expect(asked.withLock { $0 } == 9)
    }

    /// The events that wait behind a question without an answer are limited: those over
    /// the limit are left out, and events are taken again once fewer wait. The typing ends
    /// at the gap, though nothing else ends it, and so does the press: a release after the
    /// gap is not joined to a press before it.
    @Test(.timeLimit(.minutes(1))) func theEventsThatWaitAreLimited() async throws {
        let held = TestSuspension()
        let routed = try await makeRouted(element: {
            await held.suspendOnce()
            return .value(nil)
        })
        // The first press waits for its answer, and what comes behind it waits for the press.
        let first = try #require(await routed.input.receive(.mouseDown(button: .right, location: .zero, clickCount: 1, modifiers: []), at: start))
        try await held.waitForArrival(during: first)
        var taken = [first]
        // A press of the other button stays held: nothing releases it before the gap.
        taken.append(try #require(await routed.input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start)))
        for index in 2..<(InputEventRecorder.maximumWaitingCount + 50) {
            if let task = await routed.input.receive(key("b"), at: start.addingTimeInterval(Double(index) * 0.001)) { taken.append(task) }
        }
        #expect(taken.count == InputEventRecorder.maximumWaitingCount)
        held.release()
        for task in taken { await task.value }
        // Nothing ends the typing between the keys before the gap and those after it.
        await type("after", into: routed.input, from: 10)
        await routed.input.receive(.mouseUp(button: .left, location: CGPoint(x: 500, y: 500)), at: start.addingTimeInterval(20))?.value
        let values = try await routed.values()
        #expect(values.compactMap { $0["text"] as? String } == [String(repeating: "b", count: InputEventRecorder.maximumWaitingCount - 2), "after"])
        #expect(!values.contains { $0["toX"] != nil })
    }

    /// A press and a copy are of the app that was in front in the turn of the main thread
    /// that received them, whatever comes to the front right after.
    @MainActor @Test(.timeLimit(.minutes(1))) func aPressAndACopyBelongToTheAppInFrontWhenReceived() async throws {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        let front = Mutex("com.example.first")
        let context = InputContext(
            frontBundleID: { front.withLock { $0 } }, isSecureInputOn: { false }, keyboard: { _ in .answered(.value(KeyboardTarget())) }, element: { _, _ in .value(nil) }
        )
        let input = InputEventRecorder(log: recorder, context: context, clock: TestClock())
        let press = try #require(input.receive(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), at: start))
        let copy = try #require(input.receive(.clipboard(types: ["public.utf8-plain-text"], text: "copied", files: []), at: start.addingTimeInterval(1)))
        // Another app comes to the front at once, in the same turn: nothing was waited for.
        front.withLock { $0 = "com.example.second" }
        await press.value
        await copy.value
        await recorder.drain()
        let events = try await library.events(from: .distantPast, to: .distantFuture)
        #expect(events.count == 2 && events.allSatisfy { $0.value.contains("com.example.first") })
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
        let given = Mutex<[ExcludedApps]>([])
        let context = InputContext(
            frontBundleID: { "com.example.editor" }, isSecureInputOn: { false }, keyboard: { _ in .answered(.value(KeyboardTarget())) },
            element: { point, excluded in
                given.withLock { $0.append(excluded) }
                return point == .zero ? .excluded : .value(nil)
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
        #expect(given.withLock { $0 }.allSatisfy { $0.isExcluded("com.example.vault") } && given.withLock { $0.count } == 2)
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
