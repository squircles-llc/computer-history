import Foundation
import Security
import Synchronization
import Testing
@testable import App

/// Downloads from a server in the test process, which fails in the ways a real one can.
@Suite(.timeLimit(.minutes(2)), .temporaryFolder)
nonisolated struct ModelDownloaderTests {
    /// A server with a model's archive, a folder to download into, and downloaders that do not
    /// really wait between tries but note how long they were asked to wait.
    private final class Scene: Sendable {
        let server: TestHTTPServer
        let directory: URL
        let weights: Data
        let tokenizer = Data("{\"model\": \"words\"}".utf8)
        /// The archive's bytes, as the server has them.
        let archive: Data
        let pauses = Mutex<[Duration]>([])
        let retry = TestSuspension()

        static let archiveName = "test-model.aar"
        /// Bytes that do not compress, made once for every test: drawing them byte by byte
        /// for each test held every thread of the tasks' pool while tests ran together.
        static let weights: Data = {
            var bytes = Data(count: 300_000)
            bytes.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
            return bytes
        }()

        init() async throws {
            server = try await TestHTTPServer()
            directory = TemporaryFolder.current.appending(path: "ModelDownloaderTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            weights = Self.weights
            let file = directory.appending(path: Self.archiveName)
            try TestArchive.make(["Model.mlmodelc/weights/weight.bin": weights, "tokenizer.json": tokenizer], at: file)
            archive = try Data(contentsOf: file)
            try FileManager.default.removeItem(at: file)
            server.setFile(archive, at: Self.archiveName)
        }

        deinit {
            server.stop()
        }

        var staging: URL { directory.appending(path: "staging") }
        var part: URL { staging.appending(path: "\(Self.archiveName).part") }
        var location: LibraryLocation { LibraryLocation(directory: directory.appending(path: "library")) }

        func package(sha256: String? = nil, productNames: [String] = ["Model.mlmodelc", "tokenizer.json"]) -> ModelPackage {
            let archive = TestArchive.description(
                of: archive, at: server.baseURL.appending(path: Self.archiveName), unpackedByteCount: Int64(weights.count + tokenizer.count),
                sha256: sha256
            )
            return ModelPackage(identifier: "test-model", productNames: productNames, archives: [archive])
        }

        func downloader(
            network: NetworkState = .unlimited, availableSpace: Int64? = nil,
            allowsLimitedNetwork: Bool = false, stallingAfter count: Int? = nil
        ) -> ModelDownloader {
            ModelDownloader(
                conditions: conditions(network: network, availableSpace: availableSpace, stallingAfter: count),
                allowsLimitedNetwork: allowsLimitedNetwork
            )
        }

        /// When the server stops after a prefix, hold the retry until the test
        /// releases it. The session can time out before the test closes the connection.
        func conditions(
            network: NetworkState = .unlimited, availableSpace: Int64? = nil, stallingAfter count: Int? = nil
        ) -> ModelDownloader.Conditions {
            if let count { server.addFaults([.stallAfter(count)], at: Self.archiveName) }
            return .test(network: network, availableSpace: availableSpace) { [self] duration in
                pauses.withLock { $0.append(duration) }
                if count != nil {
                    await retry.suspendOnce()
                    try Task.checkCancellation()
                }
            }
        }

        func archiveRequests() -> [TestHTTPServer.Request] { server.requests.filter { $0.path == Self.archiveName } }

        func writePart(_ data: Data) throws {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try data.write(to: part)
        }
    }

    @Test func aModelIsDownloadedCheckedAndUnpackedWhole() async throws {
        let scene = try await Scene()
        let package = scene.package()
        #expect(!package.isInstalled(in: scene.location))
        let downloader = scene.downloader()
        try await downloader.install(package, in: scene.location)

        let directory = package.directory(in: scene.location)
        #expect(package.isInstalled(in: scene.location))
        #expect(try Data(contentsOf: directory.appending(path: "Model.mlmodelc/weights/weight.bin")) == scene.weights)
        #expect(try Data(contentsOf: directory.appending(path: "tokenizer.json")) == scene.tokenizer)
        #expect(downloader.receivedByteCount == package.byteCount)
        // Nothing of the download is left beside the model.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.deletingLastPathComponent().path) == ["test-model"])
    }

    /// As when a new form of a model replaces the one an earlier version installed.
    @Test func aNewModelReplacesTheOldOneWholeAndAFailureLeavesTheOldOne() async throws {
        let scene = try await Scene()
        let package = scene.package()
        let directory = package.directory(in: scene.location)
        let old = directory.appending(path: "old.mlpackage/weights.bin")
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old weights".utf8).write(to: old)

        // An archive that lacks a product fails after the download and leaves the old model.
        await #expect(throws: ModelDownloadError.self) {
            try await scene.downloader().install(scene.package(productNames: ["Model.mlmodelc", "tokenizer.json", "vocab.json"]), in: scene.location)
        }
        #expect(try Data(contentsOf: old) == Data("old weights".utf8))

        try await scene.downloader().install(package, in: scene.location)
        #expect(package.isInstalled(in: scene.location))
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["Model.mlmodelc", "tokenizer.json"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.deletingLastPathComponent().path) == ["test-model"])
    }

    @Test func aFileThatIsPartlyThereIsContinued() async throws {
        let scene = try await Scene()
        try scene.writePart(scene.archive.prefix(100_000))
        try await scene.downloader().fetch(scene.package(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: Scene.archiveName)) == scene.archive)
        #expect(scene.archiveRequests() == [TestHTTPServer.Request(path: Scene.archiveName, rangeStart: 100_000)])

        // A file that is whole and intact is not asked for again.
        try await scene.downloader().fetch(scene.package(), into: scene.staging)
        #expect(scene.server.requests.count == 1)
    }

    @Test func aServerThatSendsTheWholeFileInsteadOfTheRestIsAccepted() async throws {
        let scene = try await Scene()
        try scene.writePart(scene.archive.prefix(100_000))
        scene.server.addFaults([.ignoreRange], at: Scene.archiveName)
        try await scene.downloader().fetch(scene.package(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: Scene.archiveName)) == scene.archive)
    }

    @Test func aConnectionThatDropsMidFileIsPickedUpWhereItStopped() async throws {
        let scene = try await Scene()
        defer { scene.retry.release() }
        let downloader = scene.downloader(stallingAfter: 120_000)
        let package = scene.package()
        let task = Task { try await downloader.fetch(package, into: scene.staging) }
        // The connection is cut once what was sent has arrived.
        while downloader.receivedByteCount < 120_000 { try await Task.sleep(for: .milliseconds(10)) }
        scene.server.cutConnections()
        try await scene.retry.waitForArrival(during: Task { await task.result })
        #expect(scene.archiveRequests().count == 1)
        scene.retry.release()
        try await task.value
        #expect(try Data(contentsOf: scene.staging.appending(path: Scene.archiveName)) == scene.archive)
        let requests = scene.archiveRequests()
        #expect(requests.count == 2)
        #expect(requests.first?.rangeStart == nil)
        let resumed = try #require(requests.last?.rangeStart)
        #expect(resumed == 120_000)
        #expect(scene.pauses.withLock { $0 } == [.seconds(1)])
    }

    @Test func aFileThatIsNotTheOneDescribedIsRefused() async throws {
        let scene = try await Scene()
        let package = scene.package(sha256: String(repeating: "0", count: 64))
        await #expect(throws: ModelDownloadError.damaged(path: Scene.archiveName)) {
            try await scene.downloader().install(package, in: scene.location)
        }
        // It came whole in one piece, so asking again would bring the same file.
        #expect(scene.archiveRequests().count == 1)
        #expect(!FileManager.default.fileExists(atPath: package.directory(in: scene.location).path))
        #expect(!package.isInstalled(in: scene.location))
    }

    @Test func aFileMadeOfWrongPiecesIsFetchedWholeOnce() async throws {
        let scene = try await Scene()
        // What an earlier download left is not the start of the file the server has now.
        try scene.writePart(Data(repeating: 7, count: 100_000))
        try await scene.downloader().fetch(scene.package(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: Scene.archiveName)) == scene.archive)
        #expect(scene.archiveRequests().map(\.rangeStart) == [100_000, nil])
    }

    @Test func anArchiveThatLacksAProductLeavesNoModel() async throws {
        let scene = try await Scene()
        let package = scene.package(productNames: ["Model.mlmodelc", "tokenizer.json", "vocab.json"])
        await #expect(throws: ModelDownloadError.damaged(path: "vocab.json")) {
            try await scene.downloader().install(package, in: scene.location)
        }
        let directory = package.directory(in: scene.location)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathExtension("install").path))
    }

    @Test func aFileThatIsNotAnArchiveLeavesNoModel() async throws {
        let scene = try await Scene()
        let notAnArchive = Data("not an archive".utf8)
        scene.server.setFile(notAnArchive, at: Scene.archiveName)
        let archive = TestArchive.description(of: notAnArchive, at: scene.server.baseURL.appending(path: Scene.archiveName), unpackedByteCount: 10)
        let package = ModelPackage(identifier: "test-model", productNames: ["tokenizer.json"], archives: [archive])
        await #expect {
            try await scene.downloader().install(package, in: scene.location)
        } throws: { error in
            if case .failed = error as? ModelDownloadError { true } else { false }
        }
        let directory = package.directory(in: scene.location)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathExtension("install").path))
    }

    @Test func aFileTheSourceDoesNotHaveEndsTheDownloadAtOnce() async throws {
        let scene = try await Scene()
        scene.server.setFile(nil, at: Scene.archiveName)
        let package = scene.package()
        await #expect(throws: ModelDownloadError.unavailable(status: 404)) {
            try await scene.downloader().install(package, in: scene.location)
        }
        #expect(scene.server.requests.count == 1)
        #expect(scene.pauses.withLock { $0 }.isEmpty)
        #expect(!package.isInstalled(in: scene.location))
    }

    @Test func aBusyServerIsTriedAgainAfterTheWaitItAsksFor() async throws {
        let scene = try await Scene()
        scene.server.addFaults(
            [.status(503), .status(503), .status(429, headers: ["Retry-After": "7"]), .status(503, headers: ["Retry-After": "86400"])],
            at: Scene.archiveName
        )
        try await scene.downloader().fetch(scene.package(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: Scene.archiveName)) == scene.archive)
        #expect(scene.archiveRequests().count == 5)
        // The wait doubles, and a wait the server names is taken as named, however long.
        #expect(scene.pauses.withLock { $0 } == [.seconds(1), .seconds(2), .seconds(7), .seconds(86400)])
    }

    @Test func aSourceThatDoesNotAnswerIsTriedAgainWithLongerWaits() async throws {
        let scene = try await Scene()
        let package = scene.package()
        scene.server.stopAnswering()
        let pauses = Mutex<[Duration]>([])
        var conditions = ModelDownloader.Conditions.test()
        // The test ends the download once it has seen the waits grow to their longest.
        conditions.pause = { duration in
            if pauses.withLock({ $0.append(duration); return $0.count }) == 12 { throw CancellationError() }
        }
        await #expect(throws: CancellationError.self) {
            try await ModelDownloader(conditions: conditions, allowsLimitedNetwork: false).fetch(package, into: scene.staging)
        }
        #expect(pauses.withLock { $0 } == [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 600, 600].map { .seconds($0) })
    }

    @Test func theWaitBetweenTriesIsDrawnUpToTheDoubledWait() {
        let jitter = ModelDownloader.Conditions.real.jitter
        let draws = (0..<200).map { _ in jitter(.seconds(8)) }
        #expect(draws.allSatisfy { $0 >= .zero && $0 <= .seconds(8) })
        #expect(Set(draws).count > 100)
    }

    @Test func aDownloadWaitsWhileThereIsNoNetwork() async throws {
        let scene = try await Scene()
        let package = scene.package()
        let downloader = scene.downloader(network: .none)
        let task = Task { try await downloader.fetch(package, into: scene.staging) }
        while downloader.wait != .network { try await Task.sleep(for: .milliseconds(10)) }
        // Nothing is asked and nothing counts as a failure, and it can still be cancelled.
        // The downloader's time passes only in the pauses it asks for, which the test
        // records, so it waits for the network and for nothing else.
        #expect(downloader.wait == .network)
        #expect(scene.server.requests.isEmpty)
        #expect(scene.pauses.withLock { $0 }.isEmpty)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aDownloadGoesOnWhenTheNetworkComesBack() async throws {
        let scene = try await Scene()
        let package = scene.package()
        let network = AsyncStream<NetworkState>.makeStream()
        network.continuation.yield(.none)
        let downloader = ModelDownloader(conditions: .test(networkStates: { network.stream }), allowsLimitedNetwork: false)
        let task = Task { try await downloader.fetch(package, into: scene.staging) }
        while downloader.wait != .network { try await Task.sleep(for: .milliseconds(10)) }
        network.continuation.yield(.unlimited)
        try await task.value
        #expect(try Data(contentsOf: scene.staging.appending(path: Scene.archiveName)) == scene.archive)
    }

    @Test(arguments: [(NetworkState.constrained, ModelDownloader.Wait.constrainedNetwork), (.expensive, .expensiveNetwork)])
    func aLimitedNetworkIsUsedOnlyWhenAllowed(network: NetworkState, wait: ModelDownloader.Wait) async throws {
        let scene = try await Scene()
        let package = scene.package()
        let downloader = scene.downloader(network: network)
        let task = Task { try await downloader.fetch(package, into: scene.staging) }
        while downloader.wait != wait { try await Task.sleep(for: .milliseconds(10)) }
        #expect(scene.server.requests.isEmpty)
        #expect(scene.pauses.withLock { $0 }.isEmpty)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        try await scene.downloader(network: network, allowsLimitedNetwork: true).fetch(package, into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: Scene.archiveName)) == scene.archive)
    }

    @Test(arguments: [false, true])
    func aDownloadStoppedByQuittingGoesOnAfterARelaunch(duringRetry: Bool) async throws {
        let scene = try await Scene()
        defer { scene.retry.release() }
        let package = scene.package()
        let first = scene.downloader(stallingAfter: 150_000)
        let task = Task { try await first.install(package, in: scene.location) }
        while first.receivedByteCount < 150_000 { try await Task.sleep(for: .milliseconds(10)) }
        if duringRetry {
            scene.server.cutConnections()
            try await scene.retry.waitForArrival(during: Task { await task.result })
        }
        task.cancel()
        scene.retry.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!package.isInstalled(in: scene.location))
        #expect(!FileManager.default.fileExists(atPath: package.directory(in: scene.location).path))

        // A new downloader, as after the app was quit and opened again, asks for the rest only.
        let second = scene.downloader()
        try await second.install(package, in: scene.location)
        #expect(scene.archiveRequests().map(\.rangeStart) == [nil, 150_000])
        #expect(try Data(contentsOf: package.directory(in: scene.location).appending(path: "tokenizer.json")) == scene.tokenizer)
        #expect(second.receivedByteCount == package.byteCount)
    }

    @Test func aDownloadDoesNotStartWithoutRoomForItAndTheModelUnpacked() async throws {
        let scene = try await Scene()
        let package = scene.package()
        // Room for the archive is not enough: the model is unpacked beside it.
        let roomForArchive = package.byteCount + 1000
        await #expect(throws: ModelDownloadError.insufficientSpace(needed: package.byteCount + package.unpackedByteCount, available: roomForArchive)) {
            try await scene.downloader(availableSpace: roomForArchive).fetch(package, into: scene.staging)
        }
        #expect(scene.server.requests.isEmpty)

        // What is already there does not have to fit again.
        try scene.writePart(scene.archive.prefix(Int(package.byteCount) - 500))
        try await scene.downloader(availableSpace: package.unpackedByteCount + 1000).fetch(package, into: scene.staging)
    }

    @Test @MainActor func aStoreDownloadsOnItsOwnSaysWhyADownloadEndedAndUsesTheModelWhenItCame() async throws {
        let scene = try await Scene()
        let package = scene.package()
        scene.server.addFaults([.status(404)], at: Scene.archiveName)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ModelDownloaderTests-\(UUID().uuidString)")))
        let installed = Mutex<[URL]>([])
        let deleted = Mutex(0)
        let store = ModelStore(
            package: package, location: scene.location, conditions: .test(), preferences: preferences,
            onInstalled: { url in installed.withLock { $0.append(url) } }, onDeleted: { deleted.withLock { $0 += 1 } }
        )
        #expect(store.state == .notDownloaded)

        await store.downloadAutomatically()
        #expect(store.state == .notDownloaded)
        #expect(store.lastError == .unavailable(status: 404))
        #expect(installed.withLock { $0 }.isEmpty)

        await store.downloadAutomatically()
        #expect(store.lastError == nil)
        #expect(store.state == .installed)
        while installed.withLock({ $0 }).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(installed.withLock { $0 } == [package.directory(in: scene.location)])

        // A store made later finds the model there.
        let later = ModelStore(package: package, location: scene.location, conditions: .test(), preferences: preferences, onInstalled: { _ in }, onDeleted: {})
        #expect(later.state == .installed)

        // A model the user deleted is not downloaded again until the user asks.
        store.delete()
        #expect(store.state == .notDownloaded)
        #expect(!package.isInstalled(in: scene.location))
        while deleted.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let requests = scene.server.requests.count
        await store.downloadAutomatically()
        #expect(store.state == .notDownloaded)
        #expect(scene.server.requests.count == requests)
        store.download()
        await store.downloadAutomatically()
        #expect(store.state == .installed)
    }

    @Test(arguments: [false, true]) @MainActor
    func aStoppedDownloadIsNotStartedOnItsOwn(duringRetry: Bool) async throws {
        let scene = try await Scene()
        defer { scene.retry.release() }
        let package = scene.package()
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ModelDownloaderTests-\(UUID().uuidString)")))
        let store = ModelStore(
            package: package, location: scene.location, conditions: scene.conditions(stallingAfter: 150_000), preferences: preferences,
            onInstalled: { _ in }, onDeleted: {}
        )
        store.download()
        let finished = Task { await store.downloadAutomatically() }
        while case .downloading(let fraction) = store.state, fraction == 0 { try await Task.sleep(for: .milliseconds(10)) }
        if duringRetry {
            scene.server.cutConnections()
            try await scene.retry.waitForArrival(during: finished)
        }
        store.cancelDownload()
        scene.retry.release()
        await finished.value
        #expect(store.state == .notDownloaded)
        #expect(store.lastError == nil)

        // As at the next launch.
        let next = ModelStore(
            package: package, location: scene.location, conditions: .test(), preferences: preferences, onInstalled: { _ in }, onDeleted: {}
        )
        await next.downloadAutomatically()
        #expect(next.state == .notDownloaded)
        #expect(scene.archiveRequests().count == 1)
    }

    @Test @MainActor func aDownloadPausedForLowDataModeGoesOnWhenTheUserResumesIt() async throws {
        let scene = try await Scene()
        let package = scene.package()
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ModelDownloaderTests-\(UUID().uuidString)")))
        let store = ModelStore(
            package: package, location: scene.location, conditions: .test(network: .constrained), preferences: preferences,
            onInstalled: { _ in }, onDeleted: {}
        )
        let done = Task { await store.downloadAutomatically() }
        while store.state != .waiting(0, .constrainedNetwork) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(scene.server.requests.isEmpty)
        store.resume()
        await done.value
        #expect(store.state == .installed)
        #expect(scene.archiveRequests().count == 1)
    }

    @Test @MainActor func aDownloadResumedThenStoppedAtOnceStaysStopped() async throws {
        let scene = try await Scene()
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ModelDownloaderTests-\(UUID().uuidString)")))
        let store = ModelStore(
            package: scene.package(), location: scene.location, conditions: .test(network: .constrained), preferences: preferences,
            onInstalled: { _ in }, onDeleted: {}
        )
        let done = Task { await store.downloadAutomatically() }
        while store.state != .waiting(0, .constrainedNetwork) { try await Task.sleep(for: .milliseconds(10)) }
        store.resume()
        store.cancelDownload()
        await done.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.state == .notDownloaded)
        #expect(scene.archiveRequests().isEmpty)
    }

    @Test @MainActor func stoppingADownloadDeletesOnlyAnEarlierFormOfTheModel() async throws {
        for earlier in [true, false] {
            let scene = try await Scene()
            var package = scene.package()
            package.earlierProductNames = ["Model.mlpackage"]
            let directory = package.directory(in: scene.location)
            // A model of an earlier form, or one whose download stopped before all its products came.
            let file = directory.appending(path: earlier ? "Model.mlpackage/weights.bin" : "tokenizer.json")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("old".utf8).write(to: file)
            let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ModelDownloaderTests-\(UUID().uuidString)")))
            let store = ModelStore(
                package: package, location: scene.location, conditions: .test(network: .constrained), preferences: preferences,
                onInstalled: { _ in }, onDeleted: {}
            )
            let done = Task { await store.downloadAutomatically() }
            while store.state != .waiting(0, .constrainedNetwork) { try await Task.sleep(for: .milliseconds(10)) }
            store.cancelDownload()
            await done.value
            #expect(FileManager.default.fileExists(atPath: file.path) == !earlier)
        }
    }

    @Test func aServersHeadersAreRead() {
        #expect(ModelFileTransfer.firstByte(ofRange: "bytes 100-199/200") == 100)
        #expect(ModelFileTransfer.firstByte(ofRange: nil) == nil)
        #expect(ModelFileTransfer.delay(ofRetryAfter: "120") == .seconds(120))
        #expect(ModelFileTransfer.delay(ofRetryAfter: nil) == nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        #expect(ModelFileTransfer.delay(ofRetryAfter: formatter.string(from: now.addingTimeInterval(90)), now: now) == .seconds(90))
    }
}
