import Foundation
import Testing
@testable import App

@MainActor @Suite(.temporaryFolder) struct AppLaunchTests {
    private let device = DeviceIdentity(identifier: "TEST", model: "Test1,1")

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func quittingWaitsForTheLibraryAndClosesItWithoutStartingRecorders(duringPreparation: Bool) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Launch-\(UUID())"))
        let launch = AppLaunch()
        let hold = TestSuspension()
        defer { hold.release() }
        var retained: Library?
        var prepared = false
        var finished = false
        launch.start(
            open: {
                let library = try await Library.open(at: { location }, device: { device })
                retained = library
                if !duringPreparation { await hold.suspendOnce() }
                return library
            },
            prepare: { library in
                prepared = true
                let services = try await makeServices(library)
                await hold.suspendOnce()
                return services
            },
            finish: { _ in finished = true }
        )
        let task = try #require(launch.pending)
        try await hold.waitForArrival(during: task)
        let stopping = try #require(launch.stop())
        #expect(launch.stop() == nil)
        #expect(throws: LibraryLock.Failure.self) { try Library(location: location, device: device) }
        hold.release()
        await stopping.value
        #expect(!finished)
        #expect(prepared == duringPreparation)
        let next = try Library(location: location, device: device)
        let closed = try #require(retained)
        await #expect(throws: Library.LibraryClosedError.self) {
            try await closed.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: .now))
        }
        try await next.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aLaunchReadyDuringTheQuitQuestionWaitsForTheAnswer(quit: Bool) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Launch-\(UUID())"))
        let launch = AppLaunch()
        let (ready, signal) = AsyncStream<Void>.makeStream()
        var started: AppServices?
        launch.start(
            open: { try Library(location: location, device: device) },
            prepare: { library in
                let services = try await makeServices(library)
                launch.isConfirmingQuit = true
                signal.finish()
                return services
            },
            finish: { result in started = try? result.get() }
        )
        let task = try #require(launch.pending)
        for await _ in ready {}
        #expect(launch.pending != nil)
        #expect(started == nil)
        if quit { _ = launch.stop() } else { launch.isConfirmingQuit = false }
        await task.value
        #expect((started == nil) == quit)
        try await started?.library.close()
        try await Library(location: location, device: device).close()
    }

    @Test func quittingBeforeWorkStartsDoesNotOpenTheLibrary() async throws {
        let launch = AppLaunch()
        launch.start(
            open: {
                Issue.record("An abandoned launch opened the library")
                throw CancellationError()
            },
            prepare: makeServices,
            finish: { _ in Issue.record("An abandoned launch showed the interface") }
        )
        let stopping = try #require(launch.stop())
        await stopping.value
    }

    @Test func aSuccessfulLaunchHandsOffTheOpenLibraryOnce() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Launch-\(UUID())"))
        let launch = AppLaunch()
        var results: [Result<AppServices, any Error>] = []
        launch.start(
            open: { try Library(location: location, device: device) },
            prepare: makeServices,
            finish: { results.append($0) }
        )
        let task = try #require(launch.pending)
        await task.value
        #expect(launch.stop() == nil)
        #expect(results.count == 1)
        let services = try #require(results.first).get()
        #expect(throws: LibraryLock.Failure.self) { try LibraryLock(directory: location.directory) }
        try await services.library.close()
    }

    private func makeServices(_ library: Library) async throws -> AppServices {
        let defaults = try #require(UserDefaults(suiteName: "Launch-\(UUID())"))
        return await AppServices(
            preferences: Preferences(defaults: defaults), library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
    }

    @Test func aFailureClosesTheLibraryBeforeReportingIt() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Launch-\(UUID())"))
        let launch = AppLaunch()
        var reported = false
        launch.start(
            open: { try Library(location: location, device: device) },
            prepare: { _ in throw CocoaError(.fileReadCorruptFile) },
            finish: { result in
                if case .failure(let error as CocoaError) = result { reported = error.code == .fileReadCorruptFile }
                #expect(launch.stop() == nil)
                #expect(throws: Never.self) { try LibraryLock(directory: location.directory) }
            }
        )
        let task = try #require(launch.pending)
        await task.value
        #expect(reported)
    }
}
