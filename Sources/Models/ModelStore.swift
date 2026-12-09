import Foundation
import OSLog

extension Notification.Name {
    static let modelStateDidChange = Notification.Name("ModelStore.stateDidChange")
}

/// Whether a model is on this Mac, and the means to download or delete it.
///
/// Whoever uses the model is told when it comes and when it goes.
final class ModelStore {
    enum State: Equatable {
        case notDownloaded
        /// The fraction downloaded, from 0 to 1.
        case downloading(Double)
        /// The download waits, for a network connection or before it tries again.
        case waiting(Double)
        /// Downloaded; the files are being checked and the model compiled for this Mac.
        case installing
        case installed
    }

    let package: ModelPackage
    private let location: LibraryLocation
    private let conditions: ModelDownloader.Conditions
    private let onInstalled: (URL) async -> Void
    private let onDeleted: () async -> Void
    private var downloadTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "Models", category: "ModelStore")

    private(set) var state: State = .notDownloaded {
        didSet {
            guard state != oldValue else { return }
            NotificationCenter.default.post(name: .modelStateDidChange, object: self)
        }
    }

    /// Why the last download ended without the model, until another download starts.
    private(set) var lastError: ModelDownloadError?

    /// Whether a source publishes the model's files.
    var canDownload: Bool { package.download != nil }

    /// - Parameters:
    ///   - onInstalled: Called with the model's folder when the model is there: at once for
    ///     one that is installed already, and after a download.
    ///   - onDeleted: Called after the model was deleted.
    init(
        package: ModelPackage, location: LibraryLocation, conditions: ModelDownloader.Conditions = ModelDownloader.Conditions(),
        onInstalled: @escaping (URL) async -> Void, onDeleted: @escaping () async -> Void
    ) {
        self.package = package
        self.location = location
        self.conditions = conditions
        self.onInstalled = onInstalled
        self.onDeleted = onDeleted
        if package.isInstalled(in: location) {
            state = .installed
            Task { await onInstalled(package.directory(in: location)) }
        }
    }

    func download() {
        guard state == .notDownloaded, let download = package.download else { return }
        lastError = nil
        state = .downloading(0)
        let downloader = ModelDownloader(conditions: conditions)
        let total = Double(max(download.byteCount, 1))
        downloadTask = Task { [package, location] in
            let progress = Task {
                while !Task.isCancelled {
                    let fraction = min(Double(downloader.receivedByteCount) / total, 1)
                    state = downloader.isWaiting ? .waiting(fraction) : fraction < 1 ? .downloading(fraction) : .installing
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            do {
                try await downloader.install(package, download: download, in: location)
                progress.cancel()
                state = .installed
                await onInstalled(package.directory(in: location))
            } catch {
                progress.cancel()
                if let error = error as? ModelDownloadError {
                    logger.error("Could not download \(package.identifier, privacy: .public): \(String(describing: error), privacy: .public)")
                    lastError = error
                } else if !(error is CancellationError) {
                    lastError = .failed(description: error.localizedDescription)
                }
                state = .notDownloaded
            }
        }
    }

    /// Stops the download. What has arrived stays, and the next download goes on from there.
    func cancelDownload() {
        downloadTask?.cancel()
    }

    /// Deletes the model, and what a download of it left unfinished.
    func delete() {
        guard state == .installed else { return }
        let directory = package.directory(in: location)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: directory.appendingPathExtension("download"))
        state = .notDownloaded
        Task { await onDeleted() }
    }
}
