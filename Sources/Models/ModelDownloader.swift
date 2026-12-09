import CoreML
import CryptoKit
import Foundation
import Network
import OSLog
import Synchronization

/// Downloads a model's files, checks them and installs the model in its folder.
///
/// A download can stop at any byte, by a lost connection, a cancellation or the app
/// quitting, and the next one goes on from there: what has arrived stays in a folder
/// beside the model's folder, and the server is asked for the rest of a file. A failure
/// that can pass (no connection, a busy server) is waited out and tried again; one that
/// cannot (the file is not there, it is not the file described, the disk is full) ends the
/// download with the reason. The model's folder appears only when every product is in it.
nonisolated final class ModelDownloader: Sendable {
    /// What the downloader takes from its surroundings, so that tests can stand in for them.
    struct Conditions: Sendable {
        /// The bytes that can be written on the volume of a folder, when that is known.
        var availableSpace: @Sendable (URL) -> Int64? = { folder in
            (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        }
        /// Whether this Mac has a network connection at all. Without one a download waits
        /// for it; with one, a server that cannot be reached is a failure.
        var isNetworkAvailable: @Sendable () async -> Bool = {
            let monitor = NWPathMonitor()
            defer { monitor.cancel() }
            for await path in monitor { return path.status == .satisfied }
            return true
        }
        /// Waits before another try.
        var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        /// The wait after the first failure; it doubles with each failure up to `longestPause`.
        var firstPause: Duration = .seconds(1)
        var longestPause: Duration = .seconds(60)
        /// The longest wait a server may ask for before the download gives up on it.
        var longestRequestedPause: Duration = .seconds(600)
        /// How many failures in a row, with no byte arriving between them, end the download.
        var maximumFailureCount = 6
    }

    private struct Progress {
        var finishedByteCount: Int64 = 0
        var currentByteCount: Int64 = 0
        var isWaiting = false
    }

    private let conditions: Conditions
    private let progress = Mutex(Progress())
    private let logger = Logger(subsystem: "Models", category: "ModelDownloader")

    init(conditions: Conditions = Conditions()) {
        self.conditions = conditions
    }

    /// How many bytes of the download are on disk so far, across all files.
    var receivedByteCount: Int64 { progress.withLock { $0.finishedByteCount + $0.currentByteCount } }

    /// Whether the download is waiting, for a connection or before another try.
    var isWaiting: Bool { progress.withLock { $0.isWaiting } }

    /// Downloads `package` and installs it in its folder under `location`.
    func install(_ package: ModelPackage, download: ModelPackage.Download, in location: LibraryLocation) async throws {
        let directory = package.directory(in: location)
        let staging = directory.appendingPathExtension("download")
        try await fetch(download, into: staging)

        // The products are put together beside the model's folder and take its place in
        // one step, so the folder never holds a part of a model.
        let fileManager = FileManager.default
        let assembly = directory.appendingPathExtension("install")
        do {
            try? fileManager.removeItem(at: assembly)
            try fileManager.createDirectory(at: assembly, withIntermediateDirectories: true)
            for product in download.products {
                try Task.checkCancellation()
                let source = staging.appending(path: product.path)
                let made = product.isCompiled ? try await MLModel.compileModel(at: source) : source
                try fileManager.moveItem(at: made, to: assembly.appending(path: product.name))
            }
            try Task.checkCancellation()
            if fileManager.fileExists(atPath: directory.path) {
                _ = try fileManager.replaceItemAt(directory, withItemAt: assembly)
            } else {
                try fileManager.moveItem(at: assembly, to: directory)
            }
        } catch {
            try? fileManager.removeItem(at: assembly)
            if error is CancellationError || error is ModelDownloadError { throw error }
            // The files were what the description names, so they stay for the next try.
            throw Self.isOutOfSpace(error) ? spaceError(for: download, at: staging) : ModelDownloadError.failed(description: error.localizedDescription)
        }
        try? fileManager.removeItem(at: staging)
    }

    /// Downloads the files of `download` into `directory` at their paths. Files and parts of
    /// files that an earlier download left there are kept.
    func fetch(_ download: ModelPackage.Download, into directory: URL) async throws {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ModelDownloadError.failed(description: error.localizedDescription)
        }
        // Is there room for what is still to come, and for the compiled models beside it?
        let present = download.files.reduce(Int64(0)) { sum, file in
            let whole = Self.byteCount(of: directory.appending(path: file.path))
            return sum + min(whole ?? Self.byteCount(of: Self.partURL(of: file, in: directory)) ?? 0, file.byteCount)
        }
        let needed = download.byteCount - present + (download.products.contains(where: \.isCompiled) ? download.byteCount : 0)
        if let available = conditions.availableSpace(directory), available < needed {
            throw ModelDownloadError.insufficientSpace(needed: needed, available: available)
        }
        progress.withLock { $0 = Progress() }
        for file in download.files {
            try await fetch(file, from: download.url(of: file), into: directory, download: download)
            progress.withLock {
                $0.finishedByteCount += file.byteCount
                $0.currentByteCount = 0
            }
        }
    }

    private static func partURL(of file: ModelPackage.File, in directory: URL) -> URL {
        directory.appending(path: file.path).appendingPathExtension("part")
    }

    private func fetch(_ file: ModelPackage.File, from url: URL, into directory: URL, download: ModelPackage.Download) async throws {
        let fileManager = FileManager.default
        let destination = directory.appending(path: file.path)
        let part = Self.partURL(of: file, in: directory)
        if fileManager.fileExists(atPath: destination.path) {
            if Self.isIntact(destination, as: file) { return }
            try? fileManager.removeItem(at: destination)
        }
        do {
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw ModelDownloadError.failed(description: error.localizedDescription)
        }

        let configuration = URLSessionConfiguration.ephemeral
        // A request made while there is no connection waits for one instead of failing.
        configuration.waitsForConnectivity = true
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
            if offset > file.byteCount {
                try? fileManager.removeItem(at: part)
                offset = 0
                isOnePiece = true
            }
            progress.withLock { $0.currentByteCount = offset }
            if offset == file.byteCount {
                if Self.sha256(of: part) == file.sha256 {
                    do {
                        try fileManager.moveItem(at: part, to: destination)
                    } catch {
                        throw ModelDownloadError.failed(description: error.localizedDescription)
                    }
                    return
                }
                try? fileManager.removeItem(at: part)
                mismatchCount += 1
                logger.error("A downloaded file is not the one described: \(file.path, privacy: .public)")
                if isOnePiece || mismatchCount > 1 { throw ModelDownloadError.damaged(path: file.path) }
                isOnePiece = true
                continue
            }
            if offset > 0 { isOnePiece = false }

            let transfer = ModelFileTransfer(
                destination: part, offset: offset,
                onPosition: { position in self.progress.withLock { $0.currentByteCount = position } },
                onWaiting: { isWaiting in self.progress.withLock { $0.isWaiting = isWaiting } },
                isNetworkAvailable: conditions.isNetworkAvailable
            )
            let outcome = await transfer.run(from: url, configuration: configuration)
            try Task.checkCancellation()
            let arrived = (Self.byteCount(of: part) ?? 0) > offset

            var requestedPause: Duration?
            var lastFailure = ModelDownloadError.unreachable
            switch outcome {
            case .complete:
                // All of the file, or the connection closed early without an error: the
                // next round checks the file or asks for the rest.
                if (Self.byteCount(of: part) ?? 0) >= file.byteCount { continue }
            case .refused(let status, let retryAfter):
                switch status {
                case 416:
                    // The part is longer than the file the server has: start it over.
                    try? fileManager.removeItem(at: part)
                    isOnePiece = true
                    lastFailure = .unavailable(status: status)
                case 408, 429, 500...599:
                    if let retryAfter, retryAfter > conditions.longestRequestedPause { throw ModelDownloadError.unavailable(status: status) }
                    requestedPause = retryAfter
                    lastFailure = .unavailable(status: status)
                default:
                    throw ModelDownloadError.unavailable(status: status)
                }
            case .misplaced:
                try? fileManager.removeItem(at: part)
                isOnePiece = true
            case .failed(let error):
                guard Self.canPass(error) else { throw ModelDownloadError.failed(description: error.localizedDescription) }
            case .unwritable(let error):
                throw Self.isOutOfSpace(error) ? spaceError(for: download, at: directory) : ModelDownloadError.failed(description: error.localizedDescription)
            }

            // Bytes that arrived show the source is there; only failures with nothing between them count.
            failureCount = arrived ? 1 : failureCount + 1
            if failureCount >= conditions.maximumFailureCount { throw lastFailure }
            let doubled = conditions.firstPause * Double(1 << min(failureCount - 1, 16))
            progress.withLock { $0.isWaiting = true }
            defer { progress.withLock { $0.isWaiting = false } }
            try await conditions.pause(requestedPause ?? min(doubled, conditions.longestPause))
        }
    }

    private func spaceError(for download: ModelPackage.Download, at directory: URL) -> ModelDownloadError {
        .insufficientSpace(needed: download.byteCount, available: conditions.availableSpace(directory) ?? 0)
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

    private static func isIntact(_ url: URL, as file: ModelPackage.File) -> Bool {
        byteCount(of: url) == file.byteCount && sha256(of: url) == file.sha256
    }

    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try? handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
