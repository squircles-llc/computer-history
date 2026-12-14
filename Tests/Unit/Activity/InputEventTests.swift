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

    /// Keys belong to the app of the element that has the keyboard, also when that app is
    /// not in front: a panel that takes keys without coming forward. Each record names
    /// its app, an excluded app's keys are not kept, and a key is never recorded under
    /// the recorder for want of an answer.
    @Test(.timeLimit(.minutes(1))) func keysBelongToTheAppThatHasTheKeyboard() async throws {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.vault"])
        await recorder.drain()
        let keyboard = Mutex<Asked<Excludable<KeyboardTarget>>>(.answered(.value(KeyboardTarget(hasElement: true, bundleID: "com.example.editor"))))
        let given = Mutex<[ExcludedApps]>([])
        let context = InputContext(
            frontBundleID: { "com.example.editor" }, isSecureInputOn: { false },
            keyboard: { excluded in
                given.withLock { $0.append(excluded) }
                return keyboard.withLock { $0 }
            },
            element: { _, _ in .value(nil) }
        )
        let input = InputEventRecorder(log: recorder, context: context, clock: TestClock())
        func key(_ character: String, code: Int = kVK_ANSI_A, modifiers: [InputEvent.Modifier] = [], at offset: TimeInterval) async {
            await input.receive(.keyDown(characters: character, name: character, keyCode: UInt16(code), modifiers: modifiers, isRepeat: false), at: start.addingTimeInterval(offset))?.value
        }
        func shortcut(at offset: TimeInterval) async { await key("c", code: kVK_ANSI_C, modifiers: [.command], at: offset) }
        await key("a", at: 0)
        await key("b", at: 0.1)
        await shortcut(at: 0.2)
        // A panel of another app takes the keyboard while the editor stays in front.
        keyboard.withLock { $0 = .answered(.value(KeyboardTarget(hasElement: true, bundleID: "com.example.launcher"))) }
        await key("l", at: 1)
        await shortcut(at: 1.1)
        // The excluded app's panel: the accessibility process says so and reads nothing.
        keyboard.withLock { $0 = .answered(.excluded) }
        await key("s", at: 2)
        await shortcut(at: 2.1)
        // The app is also left out when only its name tells that it is excluded.
        keyboard.withLock { $0 = .answered(.value(KeyboardTarget(hasElement: true, bundleID: "com.example.vault"))) }
        await key("t", at: 3)
        await shortcut(at: 3.1)
        // An element whose process names no app: the keys are kept, under no app.
        keyboard.withLock { $0 = .answered(.value(KeyboardTarget(hasElement: true, bundleID: nil))) }
        await key("u", at: 4)
        await shortcut(at: 4.1)
        // No element is known to have the keyboard: the keys are of the app in front.
        keyboard.withLock { $0 = .answered(.value(KeyboardTarget())) }
        await key("f", at: 5)
        await shortcut(at: 5.1)
        // No answer: typed text is not kept, and a key that types nothing is kept under
        // the app in front.
        keyboard.withLock { $0 = .unanswered }
        await key("n", at: 6)
        await shortcut(at: 6.1)
        await input.endTyping().value
        await recorder.drain()
        let events = try await library.events(from: .distantPast, to: .distantFuture)
        let values = try events.map { try #require(JSONSerialization.jsonObject(with: Data($0.value.utf8)) as? [String: Any]) }
        #expect(values.map { ($0["text"] ?? $0["keys"]) as? String } == ["ab", "⌘C", "l", "⌘C", "u", "⌘C", "f", "⌘C", "⌘C"])
        #expect(values.map { $0["bundleID"] as? String } == [
            "com.example.editor", "com.example.editor", "com.example.launcher", "com.example.launcher", nil, nil,
            "com.example.editor", "com.example.editor", "com.example.editor",
        ])
        #expect(!events.contains { $0.value.contains(try! #require(Bundle.main.bundleIdentifier)) })
        // Each question names the apps that were excluded when the key was received.
        #expect(given.withLock { $0 }.allSatisfy { $0.isExcluded("com.example.vault") })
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
        #expect(asked.withLock { $0 } == 2)
    }

    /// The events that wait behind a question without an answer are limited: those over
    /// the limit are left out, the typing ends at the gap, and events are taken again
    /// once fewer wait.
    @Test(.timeLimit(.minutes(1))) func theEventsThatWaitAreLimited() async throws {
        let held = TestSuspension()
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        let context = InputContext(
            frontBundleID: { "com.example.editor" }, isSecureInputOn: { false },
            keyboard: { _ in
                await held.suspendOnce()
                return .answered(.value(KeyboardTarget()))
            },
            element: { _, _ in .value(nil) }
        )
        let input = InputEventRecorder(log: recorder, context: context, clock: TestClock())
        // The first key waits for its answer, and the keys behind it wait for the first.
        let first = try #require(await input.receive(key("a"), at: start))
        try await held.waitForArrival(during: first)
        var taken = 1
        for index in 1..<(InputEventRecorder.maximumWaitingCount + 50) {
            if await input.receive(key("b"), at: start.addingTimeInterval(Double(index) * 0.001)) != nil { taken += 1 }
        }
        #expect(taken == InputEventRecorder.maximumWaitingCount)
        held.release()
        await first.value
        await input.endTyping().value
        await type("after", into: input, from: 10)
        await input.endTyping().value
        await recorder.drain()
        let texts = try await library.events(from: .distantPast, to: .distantFuture).compactMap(text(of:))
        #expect(texts == ["a" + String(repeating: "b", count: InputEventRecorder.maximumWaitingCount - 1), "after"])
    }

    /// When nothing tells whether a password field has the keyboard, no part of the burst
    /// is kept, up to the end that every burst has: the rest of a secret whose first
    /// character got no answer is not the start of another burst. The question is asked
    /// once for the burst, so the keys behind the first do not each wait for an answer.
    @Test(.timeLimit(.minutes(1))) func aBurstWithoutAnAnswerIsNotKeptToItsEnd() async throws {
        let asked = Mutex(0)
        let log = try await makeLog(keyboard: {
            // Only the first question has no answer.
            asked.withLock { $0 += 1; return $0 } == 1 ? .unanswered : .answered(.value(KeyboardTarget()))
        })
        await type("sk-abcdefghijklmnop", into: log.input)
        #expect(asked.withLock { $0 } == 1)
        // A key that does something ends the burst, as it ends any.
        await log.input.receive(key("\r", code: kVK_Return), at: start.addingTimeInterval(5))?.value
        await type("after", into: log.input, from: 6)
        await log.input.endTyping().value
        let events = try await log.events()
        #expect(try events.compactMap(text(of:)) == ["after"])
        #expect(!events.contains { $0.value.contains("abcdefghijklmnop") })
        // The key that ended the burst asked whose it is, and so did the burst after it.
        #expect(asked.withLock { $0 } == 3)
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
