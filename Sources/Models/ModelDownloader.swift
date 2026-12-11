import AppleArchive
import CryptoKit
import Foundation
import Network
import OSLog
import Synchronization
import System

/// Downloads a model's archives, checks them and installs the model in its folder.
///
/// A download can stop at any byte, by a lost connection, a cancellation or the app
/// quitting, and the next one goes on from there: what has arrived stays in a folder beside
/// the model's folder, and the server is asked for the rest of a file. A failure that can pass
/// (no connection, a busy server) is waited out and tried again, for as long as the download
/// runs; one that cannot (the file is not there, it is not the file described, the disk is
/// full) ends the download with the reason. The model's folder appears only when every
/// product is in it.
nonisolated final class ModelDownloader: Sendable {
    /// What the network the Mac is on allows.
    enum NetworkState: Sendable, Equatable {
        /// No connection.
        case none
        /// The user turned on Low Data Mode for the network.
        case constrained
        /// A cellular connection or a personal hotspot.
        case expensive
        /// A connection without either limit.
        case unlimited

        init(_ path: NWPath) {
            self = path.status != .satisfied ? .none : path.isConstrained ? .constrained : path.isExpensive ? .expensive : .unlimited
        }
    }

    /// Why a download is not receiving bytes although it runs.
    enum Wait: Sendable, Equatable {
        /// The Mac has no network connection.
        case network
        /// The network is in Low Data Mode and the user did not ask to download over it.
        case constrainedNetwork
        /// The network is cellular or a hotspot and the user did not ask to download over it.
        case expensiveNetwork
        /// A request failed in a way that can pass, and the next one waits.
        case retry
    }

    /// What the downloader takes from its surroundings, so that tests can stand in for them.
    struct Conditions: Sendable {
        /// The bytes that can be written on the volume of a folder, when that is known.
        var availableSpace: @Sendable (URL) -> Int64?
        /// The state of the network now and at every change, until the stream is dropped.
        var networkStates: @Sendable () -> AsyncStream<NetworkState>
        /// Waits before another try.
        var pause: @Sendable (Duration) async throws -> Void
        /// The wait actually taken for a wait of at most this long.
        var jitter: @Sendable (Duration) -> Duration
        /// The longest wait after the first failure; it doubles with each failure up to `longestPause`.
        var firstPause: Duration = .seconds(1)
        var longestPause: Duration = .seconds(600)

        /// This Mac: its disk, its network and its clock. Waits between tries are "full
        /// jitter" (Brooker, "Exponential Backoff And Jitter", 2015): a time drawn evenly
        /// between none and the doubled wait, so that clients that failed together do not try
        /// again together.
        static var real: Conditions {
            Conditions(
                availableSpace: { folder in
                    (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
                },
                networkStates: {
                    AsyncStream { continuation in
                        let monitor = NWPathMonitor()
                        monitor.pathUpdateHandler = { continuation.yield(NetworkState($0)) }
                        continuation.onTermination = { _ in monitor.cancel() }
                        monitor.start(queue: DispatchQueue(label: "ModelDownloader.network"))
                    }
                },
                pause: { try await Task.sleep(for: $0) },
                jitter: { $0 * Double.random(in: 0...1) }
            )
        }
    }

    private struct Progress {
        var finishedByteCount: Int64 = 0
        var currentByteCount: Int64 = 0
        var wait: Wait?
    }

    private let conditions: Conditions
    /// Whether the download goes on over a network in Low Data Mode, cellular or a hotspot.
    private let allowsLimitedNetwork: Bool
    private let progress = Mutex(Progress())
    private let logger = Logger(subsystem: "Models", category: "ModelDownloader")

    init(conditions: Conditions, allowsLimitedNetwork: Bool) {
        self.conditions = conditions
        self.allowsLimitedNetwork = allowsLimitedNetwork
    }

    /// How many bytes of the download are on disk so far, across all files.
    var receivedByteCount: Int64 { progress.withLock { $0.finishedByteCount + $0.currentByteCount } }

    /// Why the download waits, while it does.
    var wait: Wait? { progress.withLock { $0.wait } }

    /// Downloads `package` and installs it in its folder under `location`.
    func install(_ package: ModelPackage, in location: LibraryLocation) async throws {
        let directory = package.directory(in: location)
        let staging = directory.appendingPathExtension("download")
        try await fetch(package, into: staging)

        // The products are unpacked beside the model's folder and take its place in one step,
        // so the folder never holds a part of a model.
        let fileManager = FileManager.default
        let assembly = directory.appendingPathExtension("install")
        do {
            try? fileManager.removeItem(at: assembly)
            try fileManager.createDirectory(at: assembly, withIntermediateDirectories: true)
            for archive in package.archives {
                try Task.checkCancellation()
                try Self.unpack(staging.appending(path: archive.name), into: assembly)
            }
            try Task.checkCancellation()
            if let missing = package.productNames.first(where: { !fileManager.fileExists(atPath: assembly.appending(path: $0).path) }) {
                throw ModelDownloadError.damaged(path: missing)
            }
            if fileManager.fileExists(atPath: directory.path) {
                _ = try fileManager.replaceItemAt(directory, withItemAt: assembly)
            } else {
                try fileManager.moveItem(at: assembly, to: directory)
            }
        } catch {
            try? fileManager.removeItem(at: assembly)
            if error is CancellationError || error is ModelDownloadError { throw error }
            // The archives are those described, so they stay for the next try.
            let available = conditions.availableSpace(staging)
            if Self.isOutOfSpace(error) || available.map({ $0 < package.unpackedByteCount }) == true {
                throw ModelDownloadError.insufficientSpace(needed: package.unpackedByteCount, available: available ?? 0)
            }
            throw ModelDownloadError.failed(description: error.localizedDescription)
        }
        try? fileManager.removeItem(at: staging)
    }

    /// Downloads the archives of `package` into `directory` under their names. Files and parts
    /// of files that an earlier download left there are kept.
    func fetch(_ package: ModelPackage, into directory: URL) async throws {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ModelDownloadError.failed(description: error.localizedDescription)
        }
        // Is there room for what is still to come, and for the model unpacked beside it?
        let present = package.archives.reduce(Int64(0)) { sum, archive in
            let whole = Self.byteCount(of: directory.appending(path: archive.name))
            return sum + min(whole ?? Self.byteCount(of: Self.partURL(of: archive, in: directory)) ?? 0, archive.byteCount)
        }
        let needed = package.byteCount - present + package.unpackedByteCount
        if let available = conditions.availableSpace(directory), available < needed {
            throw ModelDownloadError.insufficientSpace(needed: needed, available: available)
        }
        progress.withLock { $0 = Progress() }
        for archive in package.archives {
            try await fetch(archive, into: directory, package: package)
            progress.withLock {
                $0.finishedByteCount += archive.byteCount
                $0.currentByteCount = 0
            }
        }
    }

    private static func partURL(of archive: ModelPackage.Archive, in directory: URL) -> URL {
        directory.appending(path: archive.name).appendingPathExtension("part")
    }

    private func fetch(_ archive: ModelPackage.Archive, into directory: URL, package: ModelPackage) async throws {
        let fileManager = FileManager.default
        let destination = directory.appending(path: archive.name)
        let part = Self.partURL(of: archive, in: directory)
        if fileManager.fileExists(atPath: destination.path) {
            if Self.isIntact(destination, as: archive) { return }
            try? fileManager.removeItem(at: destination)
        }

        let configuration = URLSessionConfiguration.ephemeral
        // The download waits for a network itself (`waitForNetwork`), so a request made
        // without one fails at once instead of waiting inside the session.
        configuration.waitsForConnectivity = false
        // A network the user limits is used only when the user asked for it; if the Mac moves
        // to one during a request, the request fails and the download waits.
        configuration.allowsConstrainedNetworkAccess = allowsLimitedNetwork
        configuration.allowsExpensiveNetworkAccess = allowsLimitedNetwork
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil

        var failureCount = 0
        var mismatchCount = 0
        // Whether the part came in one piece in this download. A part put together from
        // pieces may be wrong because the file changed between them; a whole fetch settles it.
        var isOnePiece = Self.byteCount(of: part) == nil
        while true {
            try Task.checkCancellation()
            var offset = Self.byteCount(of: part) ?? 0
            if offset > archive.byteCount {
                try? fileManager.removeItem(at: part)
                offset = 0
                isOnePiece = true
            }
            progress.withLock { $0.currentByteCount = offset }
            if offset == archive.byteCount {
                if Self.sha256(of: part) == archive.sha256 {
                    do {
                        try fileManager.moveItem(at: part, to: destination)
                    } catch {
                        throw ModelDownloadError.failed(description: error.localizedDescription)
                    }
                    return
                }
                try? fileManager.removeItem(at: part)
                mismatchCount += 1
                logger.error("A downloaded file is not the one described: \(archive.name, privacy: .public)")
                if isOnePiece || mismatchCount > 1 { throw ModelDownloadError.damaged(path: archive.name) }
                isOnePiece = true
                continue
            }
            if offset > 0 { isOnePiece = false }

            try await waitForNetwork()
            let transfer = ModelFileTransfer(destination: part, offset: offset) { position in
                self.progress.withLock { $0.currentByteCount = position }
            }
            let outcome = await transfer.run(from: archive.url, configuration: configuration)
            try Task.checkCancellation()
            let arrived = (Self.byteCount(of: part) ?? 0) > offset

            var requestedPause: Duration?
            switch outcome {
            case .complete:
                // All of the file, or the connection closed early without an error: the
                // next round checks the file or asks for the rest.
                if (Self.byteCount(of: part) ?? 0) >= archive.byteCount { continue }
            case .refused(let status, let retryAfter):
                switch status {
                case 416:
                    // The part is longer than the file the server has: start it over.
                    try? fileManager.removeItem(at: part)
                    isOnePiece = true
                case 408, 429, 500...599:
                    requestedPause = retryAfter
                default:
                    throw ModelDownloadError.unavailable(status: status)
                }
            case .misplaced:
                try? fileManager.removeItem(at: part)
                isOnePiece = true
            case .failed(let error):
                guard Self.canPass(error) else { throw ModelDownloadError.failed(description: error.localizedDescription) }
            case .unwritable(let error):
                if Self.isOutOfSpace(error) {
                    throw ModelDownloadError.insufficientSpace(needed: package.byteCount, available: conditions.availableSpace(directory) ?? 0)
                }
                throw ModelDownloadError.failed(description: error.localizedDescription)
            }

            // Bytes that arrived show the source is there, so the waits start over.
            failureCount = arrived ? 1 : failureCount + 1
            let doubled = conditions.firstPause * Double(1 << min(failureCount - 1, 30))
            progress.withLock { $0.wait = .retry }
            defer { progress.withLock { $0.wait = nil } }
            // A wait the server asks for is taken as asked.
            try await conditions.pause(requestedPause ?? conditions.jitter(min(doubled, conditions.longestPause)))
        }
    }

    /// Returns once the Mac is on a network the download may use, and says why it waits
    /// until then.
    private func waitForNetwork() async throws {
        for await state in conditions.networkStates() {
            let wait: Wait? = switch state {
            case .none: .network
            case .constrained: allowsLimitedNetwork ? nil : .constrainedNetwork
            case .expensive: allowsLimitedNetwork ? nil : .expensiveNetwork
            case .unlimited: nil
            }
            progress.withLock { $0.wait = wait }
            if wait == nil { return }
        }
        progress.withLock { $0.wait = nil }
        try Task.checkCancellation()
    }

    /// Unpacks an Apple Archive into `directory`, with the system's own decoder.
    static func unpack(_ archive: URL, into directory: URL) throws {
        guard let file = ArchiveByteStream.fileStream(
            path: FilePath(archive.path), mode: .readOnly, options: [], permissions: FilePermissions(rawValue: 0o644)
        ) else { throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: archive]) }
        defer { try? file.close() }
        guard let decompression = ArchiveByteStream.decompressionStream(readingFrom: file) else { throw CocoaError(.fileReadCorruptFile) }
        defer { try? decompression.close() }
        guard let decoder = ArchiveStream.decodeStream(readingFrom: decompression) else { throw CocoaError(.fileReadCorruptFile) }
        defer { try? decoder.close() }
        guard let extractor = ArchiveStream.extractStream(extractingTo: FilePath(directory.path)) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: directory])
        }
        do {
            _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
        } catch {
            try? extractor.close()
            throw error
        }
        // Closing writes what the extractor still holds; its failure is the unpacking's.
        try extractor.close()
    }

    /// Whether a failed request may succeed when made again.
    private static func canPass(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed, .notConnectedToInternet,
             .internationalRoamingOff, .callIsActive, .dataNotAllowed, .badServerResponse, .cannotParseResponse, .zeroByteResource,
             .secureConnectionFailed, .resourceUnavailable, .backgroundSessionWasDisconnected, .cannotLoadFromNetwork:
            return true
        default:
            return false
        }
    }

    private static func isOutOfSpace(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) || error.code == Int(EDQUOT) { return true }
        if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isOutOfSpace) ?? false
    }

    private static func byteCount(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func isIntact(_ url: URL, as archive: ModelPackage.Archive) -> Bool {
        byteCount(of: url) == archive.byteCount && sha256(of: url) == archive.sha256
    }

    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try? handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
