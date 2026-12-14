import AppKit
import Foundation
import Synchronization
import Testing
@testable import App

/// Input at the boundary between two configurations of the log.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ActivityControllerTests {
    private final class Input: InputEventSource {
        var handler: ((InputEvent, Date) -> Void)?
        var clipboardEnabled = false
        /// The app in front, which a test can change.
        var front = "editor"
        /// Told each text typed, before its event is handed on.
        var typed: ((String) -> Void)?
        /// The time of every key typed, when a test must not depend on how fast it runs:
        /// keys three seconds apart are of two runs of typing.
        var time: Date?

        func start(handler: @escaping (InputEvent, Date) -> Void) { self.handler = handler }
        func configure(_ choices: RecordingConfiguration, at uptime: TimeInterval) {
            clipboardEnabled = !choices.isPaused && !choices.turnedOff.contains(.clipboard)
        }
        func restart() {}
        func stop() { handler = nil }

        /// Types into the app in front, which the handler waits to be told.
        func type(_ text: String) {
            typed?(text)
            handler?(.keyDown(characters: text, name: text, keyCode: 0, modifiers: [], isRepeat: false), time ?? Date())
        }
    }

    /// - Parameters:
    ///   - workspace: Where the test posts the workspace's announcements.
    ///   - keyboard: The answer about a typed character, in place of one that waits for `held`.
    private func start(
        _ input: Input, holdingFrontWindow held: TestSuspension, workspace: NotificationCenter? = nil,
        keyboard: (@Sendable (String) -> Pending<Asked<Excludable<KeyboardTarget>>>)? = nil
    ) async throws -> AppServices {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ActivityControllerTests-\(UUID().uuidString)")))
        preferences.setRecords(.screen, false)
        var system = SystemSources.test(isGranted: { _ in false })
        if let workspace { system.announcements.workspace = workspace }
        let typed = Mutex<[String]>([])
        if keyboard != nil { input.typed = { text in typed.withLock { $0.append(text) } } }
        let activity = system.activity
        system.activity = {
            var sources = activity()
            sources.input = input
            sources.counterparts = { $0 == "mobile" ? ["editor"] : [] }
            sources.inputContext.frontBundleID = { input.front }
            // The handler waits where it asks about the Mac: for a key, whether a password
            // field has the keyboard; for a press, what is under it.
            sources.inputContext.keyboard = { _ in
                // The questions are put in the order of the keys.
                if let keyboard { return keyboard(typed.withLock { $0.isEmpty ? "" : $0.removeFirst() }) }
                return Pending { give in
                    Task {
                        await held.suspendOnce()
                        give(.answered(.value(KeyboardTarget())))
                    }
                }
            }
            sources.inputContext.element = { _, _ in
                Pending { give in
                    Task {
                        await held.suspendOnce()
                        give(.answered(.excluded))
                    }
                }
            }
            return sources
        }
        let services = await AppServices(
            preferences: preferences,
            library: try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))),
            seeds: IdentifierSeeds(chunk: 1, frame: 1), system: system
        )
        services.activity.start()
        await services.activity.settle()
        return services
    }

    @Test(arguments: [RecordingSwitch.typedText, .clipboard])
    func inputCannotCrossAnOffIntervalWhileTheHandlerAwaitsItsContext(_ source: RecordingSwitch) async throws {
        let input = Input(), held = TestSuspension()
        let services = try await start(input, holdingFrontWindow: held)
        let preferences = services.preferences
        #expect(input.clipboardEnabled)
        func send(_ text: String) {
            if source == .typedText {
                input.type(text)
            } else {
                input.handler?(.clipboard(types: [], text: text, files: []), Date())
            }
        }
        // A copy waits for nothing itself; it waits behind a press that does, and that is
        // not recorded.
        if source == .clipboard { input.handler?(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), Date()) }
        send("x")
        defer { held.release() }
        try await held.waitForArrival(during: Task { await services.activity.settle() })
        preferences.setRecords(source, false)
        #expect(input.clipboardEnabled == (source != .clipboard))
        send("y")
        preferences.setRecords(source, true)
        #expect(input.clipboardEnabled)
        input.type("z")
        input.handler?(.clipboard(types: [], text: "after", files: []), Date())
        held.release()
        await services.activity.settle()

        // What was typed with its answer still awaited when typed text was turned off is
        // not kept. What was copied before copies were turned off was copied while they
        // were recorded: it is stored, in its turn. Nothing received while off is stored.
        let events = try await services.library.events(from: .distantPast, to: .distantFuture)
        #expect(events.filter { $0.kind == InputEventRecorder.typedTextKind }.map { $0.value.contains(#""text":"z""#) } == [true])
        let copies = events.filter { $0.kind == InputEventRecorder.clipboardKind }
        #expect(copies.map { $0.value.contains("after") } == (source == .clipboard ? [false, true] : [true]))
        #expect(!events.contains { $0.value.contains(#""y""#) } && events.count == copies.count + 1)
        await services.activity.shutDown()
        await services.capture.shutDown()
    }

    @Test func inputReceivedDuringAPauseCannotWaitForRecordingToResume() async throws {
        let input = Input(), held = TestSuspension()
        let services = try await start(input, holdingFrontWindow: held)
        input.type("x")
        defer { held.release() }
        try await held.waitForArrival(during: Task { await services.activity.settle() })
        services.preferences.isRecordingEnabled = false
        #expect(!input.clipboardEnabled)
        input.handler?(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), Date())
        services.preferences.isRecordingEnabled = true
        #expect(input.clipboardEnabled)
        held.release()
        await services.activity.settle()

        #expect(try await services.library.events(from: .distantPast, to: .distantFuture).isEmpty)
        await services.activity.shutDown()
        await services.capture.shutDown()
    }

    private nonisolated static let answered = Pending<Asked<Excludable<KeyboardTarget>>>(.answered(.value(KeyboardTarget())))

    /// An app that comes to the front does not end a run of typing. So what was typed
    /// before it came forward is not stored ahead of a key that follows and is not kept:
    /// the first half of a card number is not in the library when the key after the
    /// change has no answer. With every key answered the run is stored at its end, one
    /// event for each of the two apps.
    @Test(arguments: [false, true]) func anAppComingToTheFrontDoesNotEndARunOfTyping(isAnswered: Bool) async throws {
        let input = Input(), workspace = NotificationCenter()
        input.time = Date()
        let services = try await start(input, holdingFrontWindow: TestSuspension(), workspace: workspace) { text in
            text == "?" ? Pending(.unanswered) : Self.answered
        }
        for character in "4111 1111" { input.type(String(character)) }
        input.front = "other"
        workspace.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        input.type(isAnswered ? "!" : "?")
        for character in " and on" { input.type(String(character)) }
        await services.activity.settle()
        let texts = try await services.library.events(from: .distantPast, to: .distantFuture).filter { $0.kind == InputEventRecorder.typedTextKind }.map(\.value)
        #expect(texts.count == (isAnswered ? 2 : 0))
        #expect(!isAnswered || texts.first?.contains(#""bundleID":"editor""#) == true && texts.first?.contains(#""text":"4111 1111""#) == true)
        #expect(!isAnswered || texts.last?.contains(#""bundleID":"other""#) == true && texts.last?.contains(#""text":"! and on""#) == true)
        await services.activity.shutDown()
        await services.capture.shutDown()
    }

    /// A pause of recording ends the run of typing by the rule of every run, in the order
    /// of the events: what was received before it is handled to its end with the answers
    /// that have come, and none of it is skipped. The cases:
    ///
    /// 0. Typed while recording was on, with an answer for every key: stored, also when
    ///    the pause comes before the keys were handled.
    /// 1. With a key whose answer had not come at the pause: nothing of the run is stored.
    /// 2. The Mac going to sleep ends a run as a pause does.
    /// 3. A press whose answer is slow, after the typing: the typing is stored.
    /// 4. Return, then a key without an answer: Return ended the run before the pause, so
    ///    what was typed before it is stored.
    @Test(arguments: 0..<5) func aPauseOfRecordingAndSleepEndTheRunByItsRule(_ ending: Int) async throws {
        let input = Input(), workspace = NotificationCenter()
        input.time = Date()
        let held = TestSuspension()
        let services = try await start(input, holdingFrontWindow: held, workspace: workspace) { text in
            text == "?" ? Pending { _ in } : Self.answered
        }
        // A press whose answer does not come holds everything behind it: nothing that
        // follows is handled before the pause is made.
        input.handler?(.mouseDown(button: .right, location: .zero, clickCount: 1, modifiers: []), Date())
        defer { held.release() }
        try await held.waitForArrival(during: Task { await services.activity.settle() })
        for character in "typed" { input.type(String(character)) }
        if ending == 1 { input.type("?") }
        if ending == 3 { input.handler?(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), Date()) }
        if ending == 4 {
            input.handler?(.keyDown(characters: "\r", name: "\r", keyCode: 36, modifiers: [], isRepeat: false), Date())
            input.type("?")
        }
        if ending == 2 {
            workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
            held.release()
        } else {
            services.preferences.isRecordingEnabled = false
        }
        // Nothing else ends the typing: the log is waited for, not settled.
        func texts() async throws -> [String] {
            try await services.library.events(from: .distantPast, to: .distantFuture).filter { $0.kind == InputEventRecorder.typedTextKind }.map(\.value)
        }
        var stored: [String] = []
        for _ in 0..<(ending == 1 ? 40 : 2000) where stored.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
            stored = try await texts()
        }
        #expect(stored.count == (ending == 1 ? 0 : 1))
        #expect(stored.allSatisfy { $0.contains(#""text":"typed""#) })
        await services.activity.settle()
        #expect(try await texts() == stored)
        await services.activity.shutDown()
        await services.capture.shutDown()
    }

    @Test(arguments: ["Editor", "maccatalyst.EDITOR", "mobile"])
    func settlingIncludesInputReceivedBeforeExcludingItsApp(_ excluded: String) async throws {
        let input = Input(), held = TestSuspension()
        let services = try await start(input, holdingFrontWindow: held)
        input.type("a")
        defer { held.release() }
        try await held.waitForArrival(during: Task { await services.activity.settle() })
        services.preferences.excludedBundleIDs = [excluded]
        input.type("b")
        input.handler?(.clipboard(types: [], text: "copy", files: []), Date())
        input.handler?(.mouseDown(button: .left, location: .zero, clickCount: 1, modifiers: []), Date())
        held.release()
        await services.activity.settle()

        let count = try await services.library.recordingsCount(ofApps: ["editor"])
        #expect(count.events == 1)
        let events = try await services.library.events(from: .distantPast, to: .distantFuture)
        #expect(events.count == 1)
        #expect(events.first?.value.contains(#""text":"a""#) == true)
        await services.activity.shutDown()
        await services.capture.shutDown()
    }
}
