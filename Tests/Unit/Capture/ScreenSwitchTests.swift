import Foundation
import Synchronization
import Testing
@testable import App

/// The screen turned off: capture stops at once while recording stays on, and
/// starts again when it is turned on.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ScreenSwitchTests {
    private func start(takingImage: @escaping @Sendable (CaptureConfiguration) async -> Void = { _ in }) async throws -> AppServices {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ScreenSwitchTests-\(UUID().uuidString)")))
        var system = SystemSources.test()
        system.screen.displays = { configuration in
            [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) {
                await takingImage(configuration)
                return try ScreenImage(TestImages.screenImage())
            }]
        }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        services.activity.start()
        await services.activity.settle()
        await services.capture.restart(after: .zero).value
        try await check(services, state: .capturing, frames: 1)
        return services
    }

    private func check(_ services: AppServices, state: CaptureController.State, frames: Int64) async throws {
        let transition = try #require(services.capture.restartTask)
        await transition.value
        try Task.checkCancellation()
        try #require(services.capture.state == state)
        await services.capture.sealForViewing()
        #expect(try await services.library.identifierSeeds().frame == frames)
        #expect(try await services.library.frame(id: frames) != nil)
        #expect(try await services.library.frame(id: frames + 1) == nil)
    }

    @Test func aLateStartCannotPublishCapturingAfterTheSwitchIsOff() async throws {
        let held = TestSuspension()
        defer { held.release() }
        let images = Mutex(0)
        let finished = AsyncStream.makeStream(of: Bool.self)
        let services = try await start { configuration in
            let number = images.withLock { count in
                count += 1
                return count
            }
            if number == 2 {
                await held.suspendOnce()
                finished.continuation.yield(configuration.isCurrent())
                finished.continuation.finish()
            }
        }
        let old = services.capture.restart(after: .zero)
        try await held.waitForArrival(during: old)
        services.preferences.setRecords(.screen, false)
        held.release()
        await old.value
        var completion = finished.stream.makeAsyncIterator()
        let stillCurrent = await completion.next()
        #expect(stillCurrent == false)
        try await check(services, state: .turnedOff, frames: 1)
        #expect(images.withLock { $0 } == 2)
        services.preferences.setRecords(.screen, true)
        services.preferences.setRecords(.screen, false)
        services.preferences.setRecords(.screen, true)
        try await check(services, state: .capturing, frames: 2)
        #expect(images.withLock { $0 } == 3)
        await services.capture.shutDown()
        await services.activity.shutDown()
    }

    /// A new display configuration can supersede the restart for an exclusion
    /// before it runs. The previous image must already be invalid.
    @Test func aLaterRestartCannotKeepAnExcludedAppInThePicture() async throws {
        let held = TestSuspension()
        defer { held.release() }
        let requests = Mutex<[CaptureConfiguration]>([])
        let services = try await start { request in
            let count = requests.withLock { requests in
                requests.append(request)
                return requests.count
            }
            if count == 2 { await held.suspendOnce() }
        }
        let old = services.capture.restart(after: .zero)
        try await held.waitForArrival(during: old)
        let pending = try #require(requests.withLock { $0.last })
        let app = "com.example.vault"
        #expect(pending.isCurrent() && !pending.excludedApps.isExcluded(app))
        services.preferences.excludedBundleIDs = [app]
        #expect(!pending.isCurrent())
        let changed = try #require(services.capture.restartTask)
        services.capture.restart(after: .zero)
        #expect(changed.isCancelled)
        held.release()
        await old.value
        try await check(services, state: .capturing, frames: 2)
        let images = requests.withLock { $0 }
        #expect(images.count == 3)
        let latest = try #require(images.last)
        #expect(latest.isCurrent() && latest.excludedApps.isExcluded(app))
        await services.capture.shutDown()
        await services.activity.shutDown()
    }

    @Test func turningTheScreenOffStopsCaptureAlone() async throws {
        let services = try await start()
        let preferences = services.preferences
        preferences.setRecords(.screen, false)
        try await check(services, state: .turnedOff, frames: 1)
        #expect(preferences.isRecordingEnabled && services.recording.screen == .turnedOff)

        preferences.setRecords(.screen, true)
        try await check(services, state: .capturing, frames: 2)
        preferences.isRecordingEnabled = false
        try await check(services, state: .paused, frames: 2)
        preferences.setRecords(.screen, false)
        preferences.isRecordingEnabled = true
        try await check(services, state: .turnedOff, frames: 2)
        await services.capture.shutDown()
        await services.activity.shutDown()
    }
}
