import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import App

/// Downloads from a server in the test process, which fails in the ways a real one can.
@Suite(.timeLimit(.minutes(2)))
nonisolated struct ModelDownloaderTests {
    /// A server with two files, a folder to download into, and a downloader that does not
    /// really wait between tries but notes how long it was asked to wait.
    private final class Scene: Sendable {
        let server: TestHTTPServer
        let directory: URL
        let weights: Data
        let tokenizer = Data("{\"model\": \"words\"}".utf8)
        let pauses = Mutex<[Duration]>([])

        init() async throws {
            server = try await TestHTTPServer()
            directory = FileManager.default.temporaryDirectory.appending(path: "ModelDownloaderTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var generator = SystemRandomNumberGenerator()
            weights = Data((0..<300_000).map { _ in UInt8.random(in: 0...255, using: &generator) })
            server.setFile(weights, at: "model/weights.bin")
            server.setFile(tokenizer, at: "tokenizer.json")
        }

        deinit {
            server.stop()
            try? FileManager.default.removeItem(at: directory)
        }

        var staging: URL { directory.appending(path: "staging") }
        var part: URL { staging.appending(path: "model/weights.bin.part") }
        var location: LibraryLocation { LibraryLocation(directory: directory.appending(path: "library")) }

        func download(weightsSHA256: String? = nil) -> ModelPackage.Download {
            ModelPackage.Download(
                source: server.baseURL,
                files: [
                    ModelPackage.File(path: "model/weights.bin", byteCount: Int64(weights.count), sha256: weightsSHA256 ?? Self.sha256(weights)),
                    ModelPackage.File(path: "tokenizer.json", byteCount: Int64(tokenizer.count), sha256: Self.sha256(tokenizer)),
                ],
                products: [
                    ModelPackage.Product(name: "Weights.bin", path: "model/weights.bin", isCompiled: false),
                    ModelPackage.Product(name: "tokenizer.json", path: "tokenizer.json", isCompiled: false),
                ]
            )
        }

        func package(_ download: ModelPackage.Download) -> ModelPackage {
            ModelPackage(identifier: "test-model", productNames: download.products.map(\.name), download: download)
        }

        func downloader(availableSpace: Int64? = nil, isNetworkAvailable: Bool = true) -> ModelDownloader {
            var conditions = ModelDownloader.Conditions()
            conditions.isNetworkAvailable = { isNetworkAvailable }
            conditions.pause = { [self] duration in pauses.withLock { $0.append(duration) } }
            if let availableSpace { conditions.availableSpace = { _ in availableSpace } }
            return ModelDownloader(conditions: conditions)
        }

        func weightsRequests() -> [TestHTTPServer.Request] { server.requests.filter { $0.path == "model/weights.bin" } }

        static func sha256(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    @Test func aModelIsDownloadedCheckedAndInstalledWhole() async throws {
        let scene = try await Scene()
        let download = scene.download()
        let package = scene.package(download)
        #expect(!package.isInstalled(in: scene.location))
        let downloader = scene.downloader()
        try await downloader.install(package, download: download, in: scene.location)

        let directory = package.directory(in: scene.location)
        #expect(package.isInstalled(in: scene.location))
        #expect(try Data(contentsOf: directory.appending(path: "Weights.bin")) == scene.weights)
        #expect(try Data(contentsOf: directory.appending(path: "tokenizer.json")) == scene.tokenizer)
        #expect(downloader.receivedByteCount == download.byteCount)
        // Nothing of the download is left beside the model.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.deletingLastPathComponent().path) == ["test-model"])
    }

    @Test func aFileThatIsPartlyThereIsContinued() async throws {
        let scene = try await Scene()
        try FileManager.default.createDirectory(at: scene.part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try scene.weights.prefix(100_000).write(to: scene.part)
        try await scene.downloader().fetch(scene.download(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: "model/weights.bin")) == scene.weights)
        #expect(scene.weightsRequests() == [TestHTTPServer.Request(path: "model/weights.bin", rangeStart: 100_000)])

        // A file that is whole and intact is not asked for again.
        try await scene.downloader().fetch(scene.download(), into: scene.staging)
        #expect(scene.server.requests.count == 2)
    }

    @Test func aServerThatSendsTheWholeFileInsteadOfTheRestIsAccepted() async throws {
        let scene = try await Scene()
        try FileManager.default.createDirectory(at: scene.part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try scene.weights.prefix(100_000).write(to: scene.part)
        scene.server.addFaults([.ignoreRange], at: "model/weights.bin")
        try await scene.downloader().fetch(scene.download(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: "model/weights.bin")) == scene.weights)
    }

    @Test func aConnectionThatDropsMidFileIsPickedUpWhereItStopped() async throws {
        let scene = try await Scene()
        scene.server.addFaults([.dropAfter(120_000)], at: "model/weights.bin")
        try await scene.downloader().fetch(scene.download(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: "model/weights.bin")) == scene.weights)
        let requests = scene.weightsRequests()
        #expect(requests.count == 2)
        #expect(requests.first?.rangeStart == nil)
        let resumed = try #require(requests.last?.rangeStart)
        #expect(resumed > 0 && resumed <= 120_000)
        #expect(scene.pauses.withLock { $0 } == [.seconds(1)])
    }

    @Test func aFileThatIsNotTheOneDescribedIsRefused() async throws {
        let scene = try await Scene()
        let download = scene.download(weightsSHA256: String(repeating: "0", count: 64))
        let package = scene.package(download)
        await #expect(throws: ModelDownloadError.damaged(path: "model/weights.bin")) {
            try await scene.downloader().install(package, download: download, in: scene.location)
        }
        // It came whole in one piece, so asking again would bring the same file.
        #expect(scene.weightsRequests().count == 1)
        #expect(!FileManager.default.fileExists(atPath: package.directory(in: scene.location).path))
        #expect(!package.isInstalled(in: scene.location))
    }

    @Test func aFileMadeOfWrongPiecesIsFetchedWholeOnce() async throws {
        let scene = try await Scene()
        // What an earlier download left is not the start of the file the server has now.
        try FileManager.default.createDirectory(at: scene.part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 100_000).write(to: scene.part)
        try await scene.downloader().fetch(scene.download(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: "model/weights.bin")) == scene.weights)
        #expect(scene.weightsRequests().map(\.rangeStart) == [100_000, nil])
    }

    @Test func aFileTheSourceDoesNotHaveEndsTheDownloadAtOnce() async throws {
        let scene = try await Scene()
        scene.server.setFile(nil, at: "model/weights.bin")
        let download = scene.download()
        let package = scene.package(download)
        await #expect(throws: ModelDownloadError.unavailable(status: 404)) {
            try await scene.downloader().install(package, download: download, in: scene.location)
        }
        #expect(scene.server.requests.count == 1)
        #expect(scene.pauses.withLock { $0 }.isEmpty)
        #expect(!package.isInstalled(in: scene.location))
    }

    @Test func aBusyServerIsTriedAgain() async throws {
        let scene = try await Scene()
        scene.server.addFaults([.status(503), .status(503), .status(429, headers: ["Retry-After": "7"])], at: "model/weights.bin")
        try await scene.downloader().fetch(scene.download(), into: scene.staging)
        #expect(try Data(contentsOf: scene.staging.appending(path: "model/weights.bin")) == scene.weights)
        #expect(scene.weightsRequests().count == 4)
        // The wait doubles, and a wait the server names is taken as named.
        #expect(scene.pauses.withLock { $0 } == [.seconds(1), .seconds(2), .seconds(7)])
    }

    @Test func aServerThatStaysBusyEndsTheDownload() async throws {
        let scene = try await Scene()
        scene.server.addFaults(Array(repeating: .status(503), count: 10), at: "model/weights.bin")
        await #expect(throws: ModelDownloadError.unavailable(status: 503)) {
            try await scene.downloader().fetch(scene.download(), into: scene.staging)
        }
        #expect(scene.weightsRequests().count == 6)

        // A server that asks for a longer wait than anyone would sit through ends it too.
        scene.server.addFaults([.status(503, headers: ["Retry-After": "86400"])], at: "tokenizer.json")
        scene.server.setFile(nil, at: "model/weights.bin")
        try FileManager.default.createDirectory(at: scene.part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try scene.weights.write(to: scene.part)
        await #expect(throws: ModelDownloadError.unavailable(status: 503)) {
            try await scene.downloader().fetch(scene.download(), into: scene.staging)
        }
    }

    @Test func aSourceThatDoesNotAnswerEndsTheDownload() async throws {
        let scene = try await Scene()
        let download = scene.download()
        scene.server.stop()
        await #expect(throws: ModelDownloadError.unreachable) {
            try await scene.downloader().fetch(download, into: scene.staging)
        }
        #expect(scene.pauses.withLock { $0 }.count == 5)
    }

    @Test func aDownloadWaitsWhileThereIsNoNetwork() async throws {
        let scene = try await Scene()
        let download = scene.download()
        scene.server.stop()
        let downloader = scene.downloader(isNetworkAvailable: false)
        let task = Task { try await downloader.fetch(download, into: scene.staging) }
        while !downloader.isWaiting { try await Task.sleep(for: .milliseconds(10)) }
        // It does not count as a failure, and it can still be cancelled.
        try await Task.sleep(for: .milliseconds(300))
        #expect(downloader.isWaiting)
        #expect(scene.pauses.withLock { $0 }.isEmpty)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aCancelledDownloadGoesOnAfterARelaunch() async throws {
        let scene = try await Scene()
        scene.server.addFaults([.stallAfter(150_000)], at: "model/weights.bin")
        let download = scene.download()
        let package = scene.package(download)
        let first = scene.downloader()
        let task = Task { try await first.install(package, download: download, in: scene.location) }
        while first.receivedByteCount < 150_000 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!package.isInstalled(in: scene.location))
        #expect(!FileManager.default.fileExists(atPath: package.directory(in: scene.location).path))

        // A new downloader, as after the app was quit and opened again, asks for the rest only.
        let second = scene.downloader()
        try await second.install(package, download: download, in: scene.location)
        #expect(scene.weightsRequests().map(\.rangeStart) == [nil, 150_000])
        #expect(try Data(contentsOf: package.directory(in: scene.location).appending(path: "Weights.bin")) == scene.weights)
        #expect(second.receivedByteCount == download.byteCount)
    }

    @Test func aDownloadDoesNotStartWithoutRoomForIt() async throws {
        let scene = try await Scene()
        let download = scene.download()
        await #expect(throws: ModelDownloadError.insufficientSpace(needed: download.byteCount, available: 1000)) {
            try await scene.downloader(availableSpace: 1000).fetch(download, into: scene.staging)
        }
        #expect(scene.server.requests.isEmpty)

        // What is already there does not have to fit again.
        try FileManager.default.createDirectory(at: scene.part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try scene.weights.prefix(299_500).write(to: scene.part)
        try await scene.downloader(availableSpace: 1000).fetch(download, into: scene.staging)
    }

    @Test func aStoreSaysWhyADownloadEndedAndUsesTheModelWhenItCame() async throws {
        let scene = try await Scene()
        let download = scene.download()
        scene.server.addFaults([.status(404)], at: "model/weights.bin")
        var conditions = ModelDownloader.Conditions()
        conditions.pause = { _ in }
        let installed = Mutex<[URL]>([])
        let deleted = Mutex(0)
        let store = await ModelStore(
            package: scene.package(download), location: scene.location, conditions: conditions,
            onInstalled: { url in installed.withLock { $0.append(url) } }, onDeleted: { deleted.withLock { $0 += 1 } }
        )
        #expect(await store.state == .notDownloaded)
        #expect(await store.canDownload)

        await store.download()
        while await store.state != .notDownloaded { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await store.lastError == .unavailable(status: 404))
        #expect(installed.withLock { $0 }.isEmpty)

        await store.download()
        #expect(await store.lastError == nil)
        while await store.state != .installed { try await Task.sleep(for: .milliseconds(10)) }
        while installed.withLock({ $0 }).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(installed.withLock { $0 } == [scene.package(download).directory(in: scene.location)])

        // A store made later finds the model there.
        let later = await ModelStore(package: scene.package(download), location: scene.location, onInstalled: { _ in }, onDeleted: {})
        #expect(await later.state == .installed)

        await store.delete()
        #expect(await store.state == .notDownloaded)
        #expect(!scene.package(download).isInstalled(in: scene.location))
        while deleted.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }

        // A model no source has cannot be downloaded.
        let sourceless = await ModelStore(
            package: ModelPackage(identifier: "other", productNames: ["a"], download: nil), location: scene.location,
            onInstalled: { _ in }, onDeleted: {}
        )
        #expect(await !sourceless.canDownload)
        await sourceless.download()
        #expect(await sourceless.state == .notDownloaded)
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
