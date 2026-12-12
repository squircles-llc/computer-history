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
        frontBundleID: String? = "com.example.editor", isSecureEntry: Bool = false, isPrivateWindow: @escaping @Sendable () -> Bool = { false },
        element: @escaping @Sendable (CGPoint) -> InputElement? = { _ in nil }
    ) async throws -> Log {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        let library = try Library(location: location)
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        let context = InputContext(
            front: { InputContext.Front(bundleID: frontBundleID, isPrivateWindow: isPrivateWindow()) }, bundleID: { _ in nil },
            isSecureEntry: { isSecureEntry }, element: element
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

    /// Keys belong to the app they were sent to, also when it is not in front: a panel that
    /// takes keys without coming forward. Each record names its app, and an excluded app's
    /// keys are not kept.
    @Test(.timeLimit(.minutes(1))) func keysBelongToTheAppTheyWereSentTo() async throws {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()) { false }
        recorder.start()
        recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.vault"])
        await recorder.drain()
        let apps: [pid_t: String] = [10: "com.example.editor", 20: "com.example.vault"]
        let context = InputContext(front: { .init(bundleID: "com.example.editor") }, bundleID: { apps[$0] }, isSecureEntry: { false }, element: { _ in nil })
        let input = InputEventRecorder(log: recorder, context: context, clock: TestClock())
        func key(_ character: String, to process: pid_t?, code: Int = kVK_ANSI_A, modifiers: [InputEvent.Modifier] = [], at offset: TimeInterval) async {
            await input.receive(.keyDown(characters: character, name: character, keyCode: UInt16(code), modifiers: modifiers, isRepeat: false, process: process), at: start.addingTimeInterval(offset))?.value
        }
        await key("a", to: 10, at: 0)
        await key("b", to: 10, at: 0.1)
        // The excluded app's panel takes the keyboard while the editor stays in front.
        await key("s", to: 20, at: 0.2)
        await key("t", to: 20, at: 0.3)
        await key("c", to: 20, code: kVK_ANSI_C, modifiers: [.command], at: 0.4)
        await key("d", to: nil, at: 0.5)
        await input.endTyping().value
        await recorder.drain()
        let events = try await library.events(from: .distantPast, to: .distantFuture)
        let values = try events.map { try #require(JSONSerialization.jsonObject(with: Data($0.value.utf8)) as? [String: Any]) }
        #expect(values.map { $0["text"] as? String } == ["ab", "d"])
        #expect(values.map { $0["bundleID"] as? String } == ["com.example.editor", "com.example.editor"])
    }

    @Test(.timeLimit(.minutes(1))) func nothingTypedIsKeptWhileEntryIsSecure() async throws {
        let log = try await makeLog(isSecureEntry: true)
        await type("hunter2", into: log.input)
        await log.input.endTyping().value
        #expect(try await log.events().isEmpty)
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
            try Library.migrate(database, at: location, from: 0, to: 22, device: .current)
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

    /// Nothing done in a private browser window is recorded: no typing, key, copy, click or
    /// drag. Typing that goes on into another window stops at the private one.
    @Test(.timeLimit(.minutes(1))) func nothingDoneInAPrivateWindowIsRecorded() async throws {
        let isPrivate = Mutex(false)
        let target = Mutex<InputElement?>(nil)
        let log = try await makeLog(frontBundleID: "com.apple.Safari", isPrivateWindow: { isPrivate.withLock { $0 } }, element: { _ in
            target.withLock { $0 }
        })
        await type("seen", into: log.input)
        isPrivate.withLock { $0 = true }
        await type("unseen", into: log.input, from: 10)
        await log.input.endTyping().value
        await log.input.receive(key("c", code: kVK_ANSI_C, modifiers: [.command]), at: start.addingTimeInterval(20))?.value
        await log.input.receive(.clipboard(types: ["public.utf8-plain-text"], text: "unseen", files: []), at: start.addingTimeInterval(21))?.value
        let origin = CGPoint(x: -5000, y: -5000)
        await log.input.receive(.mouseDown(button: .left, location: origin, clickCount: 1, modifiers: []), at: start.addingTimeInterval(22))?.value
        await log.input.receive(.mouseUp(button: .left, location: CGPoint(x: -4900, y: -5000)), at: start.addingTimeInterval(23))?.value
        // A click in a private window behind a normal window in front is left out too.
        isPrivate.withLock { $0 = false }
        target.withLock {
            $0 = InputElement(role: "AXButton", title: "Unseen", bundleID: "com.google.Chrome", window: nil, isInPrivateWindow: true)
        }
        await log.input.receive(.mouseDown(button: .left, location: origin, clickCount: 1, modifiers: []), at: start.addingTimeInterval(24))?.value
        await log.input.receive(.mouseUp(button: .left, location: origin), at: start.addingTimeInterval(24.1))?.value
        let events = try await log.events()
        #expect(events.count == 1)
        #expect(try text(of: events[0]) == "seen")
        #expect(!events.contains { $0.value.contains("unseen") || $0.value.contains("Unseen") })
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
        guard case .keyDown("", "a", _, _, _, _) = monitor.input(from: try key(4, command: true)) else {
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
