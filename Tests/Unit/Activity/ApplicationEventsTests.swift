import AppKit
import Testing
@testable import App

/// An app's launch waits for its version, which its bundle may never give: the log still
/// keeps it in order with saving, deleting and shutting down.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ApplicationEventsTests {
    private let application = NSRunningApplication.current

    private func start(version: @escaping @Sendable (URL) -> String?) async throws -> (AppServices, Library) {
        var system = SystemSources.test()
        let activity = system.activity
        system.activity = {
            var sources = activity()
            sources.applicationVersion = version
            return sources
        }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ApplicationEventsTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        services.activity.start()
        await services.activity.settle()
        system.announcements.workspace.post(
            name: NSWorkspace.didLaunchApplicationNotification, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: application]
        )
        return (services, library)
    }

    private func launches(in library: Library) async throws -> [EventRecord] {
        try await library.events(from: .distantPast, to: .distantFuture).filter {
            $0.kind == ActivityController.applicationLaunchedKind && $0.identifier == application.bundleIdentifier
        }
    }

    /// Saving before a deletion waits for the launch, so the deletion takes it and the read
    /// that answers afterwards brings nothing back.
    @Test func aLaunchWaitingForItsVersionIsDeletedWithItsApp() async throws {
        let gate = DispatchSemaphore(value: 0)
        let (services, library) = try await start { _ in
            gate.wait()
            gate.signal()
            return "1.0"
        }
        let bundleID = try #require(application.bundleIdentifier)
        _ = await services.deleteRecordings(ofApps: [bundleID.lowercased()])
        gate.signal()
        await services.activity.settle()
        #expect(try await launches(in: library).isEmpty)
        try await library.close()
    }

    /// The last launch before the log shuts down is stored, even while its version is not read.
    @Test func theLastLaunchBeforeShuttingDownIsStored() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let (services, library) = try await start { _ in
            gate.wait()
            gate.signal()
            return "1.0"
        }
        await services.activity.shutDown()
        let stored = try await launches(in: library)
        #expect(stored.count == 1)
        try await library.close()
    }
}
