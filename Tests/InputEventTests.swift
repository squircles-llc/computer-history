import AppKit
import Carbon
import Foundation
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

    private func makeLog(frontBundleID: String? = "com.example.editor", isSecureEntry: Bool = false) async throws -> Log {
        let directory = TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        let library = try Library(location: location)
        let recorder = ActivityRecorder(library: library, sources: [], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"))
        recorder.start()
        await recorder.drain()
        // The pause that ends typing is measured in real time; a test that is slow to run
        // must not have its typing cut in two by it.
        let input = InputEventRecorder(log: recorder, isSecureEntry: { isSecureEntry }, typingPause: .seconds(3600)) { frontBundleID }
        return Log(library: library, location: location, recorder: recorder, input: input)
    }

    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func key(_ characters: String, code: Int = kVK_ANSI_A, modifiers: [InputEvent.Modifier] = []) -> InputEvent {
        .keyDown(characters: characters, name: characters, keyCode: UInt16(code), modifiers: modifiers, isRepeat: false)
    }

    private func type(_ text: String, into input: InputEventRecorder, from offset: TimeInterval = 0) async {
        for (index, character) in text.enumerated() {
            await input.handle(key(String(character)), at: start.addingTimeInterval(offset + Double(index) * 0.1))
        }
    }

    private func text(of event: App.EventRecord) throws -> String? {
        (try JSONSerialization.jsonObject(with: Data(event.value.utf8)) as? [String: Any])?["text"] as? String
    }

    @Test func nothingTypedIsKeptWhileEntryIsSecure() async throws {
        let log = try await makeLog(isSecureEntry: true)
        await type("hunter2", into: log.input)
        await log.input.finishTyping()
        #expect(try await log.events().isEmpty)
    }

    @Test func typingIsOneEventWithDeletionsApplied() async throws {
        let log = try await makeLog()
        // A delete with nothing typed yet removes something that was there before.
        await log.input.handle(key("\u{7F}", code: kVK_Delete), at: start)
        await type("helo", into: log.input)
        await log.input.handle(key("\u{7F}", code: kVK_Delete), at: start.addingTimeInterval(1))
        await type("lo", into: log.input, from: 1.1)
        // A command ends the typing and is an event of its own.
        await log.input.handle(key("s", code: kVK_ANSI_S, modifiers: [.command]), at: start.addingTimeInterval(2))
        await type("x", into: log.input, from: 3)
        await log.input.handle(key("\r", code: kVK_Return), at: start.addingTimeInterval(4))

        let events = try await log.events()
        #expect(events.map(\.kind) == ["typedText", "keyPress", "typedText", "keyPress"])
        #expect(try text(of: events[0]) == "hello")
        #expect(events[0].value.contains("\"deletedBefore\":1"))
        #expect(events[0].date == start)
        #expect(events[1].value == #"{"keyCode":1,"keys":"⌘S","modifiers":["command"]}"#)
        #expect(try text(of: events[2]) == "x")
        #expect(events[3].value == #"{"keyCode":36,"keys":"↩"}"#)
    }

    /// A key press keeps the key and the modifiers by their identifiers beside how the
    /// system's menus show them.
    @Test func aKeyPressIsNamedAsTheMenusNameIt() async throws {
        let log = try await makeLog()
        await log.input.handle(.keyDown(characters: "\u{F702}", name: "\u{F702}", keyCode: UInt16(kVK_LeftArrow), modifiers: [.command], isRepeat: false), at: start)
        await log.input.handle(.keyDown(characters: "\u{7F}", name: "\u{7F}", keyCode: UInt16(kVK_Delete), modifiers: [.command], isRepeat: false), at: start)
        await log.input.handle(.keyDown(characters: "", name: "\u{F704}", keyCode: UInt16(kVK_F1), modifiers: [.control, .shift], isRepeat: false), at: start)
        await log.input.handle(.keyDown(characters: " ", name: " ", keyCode: UInt16(kVK_Space), modifiers: [.command], isRepeat: false), at: start)
        let events = try await log.events()
        #expect(events.map(\.value) == [
            #"{"keyCode":123,"keys":"⌘←","modifiers":["command"]}"#,
            #"{"keyCode":51,"keys":"⌘⌫","modifiers":["command"]}"#,
            #"{"keyCode":122,"keys":"⌃⇧F1","modifiers":["control","shift"]}"#,
            #"{"keyCode":49,"keys":"⌘␣","modifiers":["command"]}"#,
        ])
    }

    /// Key presses and clicks stored before keys had names and modifiers had identifiers get
    /// both when the library is opened.
    @Test func keysStoredBeforeGetTheirNames() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "InputEventTests-\(UUID().uuidString)"))
        _ = try Library(location: location)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try database.execute("INSERT INTO device (identifier, model) VALUES ('OLD', 'Test1,1')")
            for value in [
                "{\"keys\":\"⌘\u{F702}\"}", "{\"keys\":\"⌘\u{7F}\"}", "{\"keys\":\"⇧⌘\u{F70E}\"}", "{\"keys\":\"⌘ \"}", "{\"keys\":\"⌘S\"}",
            ] {
                try database.run("INSERT INTO event (kind, deviceID, date, value, source) VALUES ('keyPress', 1, 0, ?, 'test')", value)
            }
            try database.run(#"INSERT INTO event (kind, deviceID, date, value, source) VALUES ('click', 1, 1, '{"button":"left","clickCount":1,"modifiers":"⌥⌘"}', 'test')"#)
            try database.execute("PRAGMA user_version = 22")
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
    @Test @MainActor func aCopyIsDescribedInPlainWords() async throws {
        let log = try await makeLog()
        let files = [URL(filePath: "/Users/me/Report.pdf"), URL(filePath: "/Users/me/Notes.txt")]
        await log.input.handle(.clipboard(types: ["public.file-url", "public.utf8-plain-text"], text: nil, files: files), at: start)
        await log.input.handle(.clipboard(types: ["public.png"], text: nil, files: []), at: start.addingTimeInterval(1))
        let events = try await log.events()
        #expect(events[0].value.contains(#""files":[{"name":"Report.pdf","path":"/Users/me/Report.pdf"},{"name":"Notes.txt","path":"/Users/me/Notes.txt"}]"#))
        let library = log.library
        let description = MomentDescription(try await library.moment(at: start.addingTimeInterval(1)))
        #expect(description.actions.map(\.text).contains("Copied “Report.pdf” and 1 more file"))
        #expect(description.actions.map(\.text).contains("Copied a PNG image"))
        #expect(!description.actions.contains { ($0.detail ?? "").contains("public.") || $0.text.contains("public.") })
    }

    @Test func secretsAreReplacedBeforeStoring() async throws {
        let log = try await makeLog()
        await type("card 4242 4242 4242 4242 ok", into: log.input)
        await log.input.finishTyping()
        await log.input.handle(.clipboard(types: ["public.utf8-plain-text"], text: "token ghp_abcdefghijklmnopqrstuvwxyz0123456789", files: []), at: start)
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

    @Test func switchesAndExclusionsAreRespected() async throws {
        let log = try await makeLog(frontBundleID: "com.example.secret")
        // Typed text and the clipboard can each be switched off.
        await log.input.configure(recordsTypedText: false, recordsClipboard: false)
        await type("unseen", into: log.input)
        await log.input.finishTyping()
        await log.input.handle(.clipboard(types: ["public.utf8-plain-text"], text: "unseen", files: []), at: start)
        #expect(try await log.events().isEmpty)

        // Nothing of an excluded app is stored, whatever the kind.
        await log.input.configure(recordsTypedText: true, recordsClipboard: true)
        log.recorder.configure(isPaused: false, excludedBundleIDs: ["com.example.secret"])
        await type("unseen", into: log.input)
        await log.input.finishTyping()
        await log.input.handle(.mouseDown(button: .left, location: CGPoint(x: -5000, y: -5000), clickCount: 1, modifiers: []), at: start)
        #expect(try await log.events().isEmpty)
    }

    @Test func aPressThatMovesIsADrag() async throws {
        let log = try await makeLog()
        // Far outside any display, so that nothing is under the pointer.
        let origin = CGPoint(x: -5000, y: -5000)
        await log.input.handle(.mouseDown(button: .left, location: origin, clickCount: 1, modifiers: [.option]), at: start)
        await log.input.handle(.mouseUp(button: .left, location: CGPoint(x: -5000, y: -4998)), at: start.addingTimeInterval(0.1))
        await log.input.handle(.mouseDown(button: .right, location: origin, clickCount: 1, modifiers: []), at: start.addingTimeInterval(1))
        await log.input.handle(.mouseUp(button: .right, location: CGPoint(x: -4900, y: -5000)), at: start.addingTimeInterval(2))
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
        #expect(value == .init(text: "the quarterly plan", isTruncated: nil, role: "AXTextArea"))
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
    /// A press is where its event says, whatever the pointer does: an event that comes from
    /// a touch, or one handled late, need not be where the pointer is.
    @Test func aPressIsWhereItsEventSays() throws {
        let place = CGPoint(x: 1234, y: 567)
        let cgEvent = try #require(CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: place, mouseButton: .right))
        let event = try #require(NSEvent(cgEvent: cgEvent))
        guard case .mouseDown(let button, let location, _, _) = InputEventMonitor.input(from: event) else {
            Issue.record("Not a press")
            return
        }
        #expect(button == .right)
        #expect(location == place)
    }

    @Test func aWindowOnTopIsKnownAsTheAppsOwn() async throws {
        // Opaque, as a menu is: a window that is nearly transparent lets clicks through.
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 4, height: 4), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.orderFrontRegardless()
        defer { window.close() }
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        // The window server places the window after the run loop has turned.
        try #require(await waitUntil { InputEventMonitor.isOwnWindow(at: center) })
        window.orderOut(nil)
        #expect(await waitUntil { !InputEventMonitor.isOwnWindow(at: center) })
    }

    @Test func theMenuBarItemIsKnownAsTheAppsOwn() async throws {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Removing a status item makes AppKit log faults about its scenes (`Lessons.md`), so
        // the item is emptied to no width and kept until the test host exits.
        Self.items.append(item)
        defer {
            item.button?.image = nil
            item.length = 0
        }
        item.button?.image = NSImage(systemSymbolName: "circle", accessibilityDescription: nil)
        // The menu bar places the item a while after it is made, longer while other tests run.
        let isPlaced = await waitUntil {
            guard let window = item.button?.window, window.isVisible, window.frame.height > 0 else { return false }
            return NSScreen.screens.contains { $0.frame.contains(NSPoint(x: window.frame.midX, y: window.frame.midY)) }
        }
        try #require(isPlaced, "The menu bar did not place the item")
        let window = try #require(item.button?.window)
        #expect(InputEventMonitor.isOwnWindow(at: NSPoint(x: window.frame.midX, y: window.frame.midY)))
    }

    /// The status items made by the tests, kept until the test host exits.
    private static var items: [NSStatusItem] = []

    /// Whether the condition came true within 10 s.
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}
