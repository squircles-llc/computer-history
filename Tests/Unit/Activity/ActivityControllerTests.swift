import Foundation
import Testing
@testable import App

/// Input at the boundary between two configurations of the log.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ActivityControllerTests {
    private final class Input: InputEventSource {
        var handler: ((InputEvent, Date) -> Void)?
        var clipboardEnabled = false

        func start(handler: @escaping (InputEvent, Date) -> Void) { self.handler = handler }
        func configure(_ choices: RecordingConfiguration, at uptime: TimeInterval) {
            clipboardEnabled = !choices.isPaused && !choices.turnedOff.contains(.clipboard)
        }
        func restart() {}
        func stop() { handler = nil }

        /// Types into the app in front, which the handler waits to be told.
        func type(_ text: String) {
            handler?(.keyDown(characters: text, name: text, keyCode: 0, modifiers: [], isRepeat: false), Date())
        }
    }

    private func start(_ input: Input, holdingFrontWindow held: TestSuspension) async throws -> AppServices {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ActivityControllerTests-\(UUID().uuidString)")))
        preferences.setRecords(.screen, false)
        var system = SystemSources.test(isGranted: { _ in false })
        let activity = system.activity
        system.activity = {
            var sources = activity()
            sources.input = input
            sources.counterparts = { $0 == "mobile" ? ["editor"] : [] }
            sources.inputContext.frontBundleID = { "editor" }
            // The handler waits where it asks about the Mac: for a key, whether a password
            // field has the keyboard; for a press, what is under it.
            sources.inputContext.keyboard = { _ in
                await held.suspendOnce()
                return .answered(.value(KeyboardTarget()))
            }
            sources.inputContext.element = { _, _ in
                await held.suspendOnce()
                return .excluded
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

        let events = try await services.library.events(from: .distantPast, to: .distantFuture)
        #expect(events.count == 2)
        #expect(events.first { $0.kind == InputEventRecorder.typedTextKind }?.value.contains(#""text":"z""#) == true)
        #expect(events.first { $0.kind == InputEventRecorder.clipboardKind }?.value.contains("after") == true)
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
