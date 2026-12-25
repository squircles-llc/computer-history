import Foundation
import OSLog

extension Notification.Name {
    static let modelStateDidChange = Notification.Name("ModelStore.stateDidChange")
}

/// Whether a model is on this Mac, and the means to download or delete it.
///
/// A model the user has not stopped or deleted is downloaded without being asked for
/// (`downloadAutomatically`). Whoever uses the model is told when it comes and when it goes.
final class ModelStore {
    enum State: Equatable {
        case notDownloaded
        /// The fraction downloaded, from 0 to 1.
        case downloading(Double)
        /// The download runs but waits, for the reason given.
        case waiting(Double, ModelDownloader.Wait)
        /// Downloaded; the files are being unpacked.
        case installing
        case installed
    }

    let package: ModelPackage
    private let location: LibraryLocation
    private let conditions: ModelDownloader.Conditions
    private let preferences: Preferences
    private let onInstalled: (URL) async -> Void
    private let onDeleted: () async -> Void
    private let beforeDeleting: (URL) -> Void
    /// The last of the calls to `onInstalled` and `onDeleted`.
    private var lastCall: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    /// Whether the download in progress may use a network in Low Data Mode, cellular or a hotspot.
    private var allowsLimitedNetwork = false
    /// Whether the download being cancelled starts again at once, as for `resume()`.
    private var restartsAfterCancellation = false
    private let logger = Logger(subsystem: "Models", category: "ModelStore")

    private(set) var state: State = .notDownloaded {
        didSet {
            guard state != oldValue else { return }
            NotificationCenter.default.post(name: .modelStateDidChange, object: self)
        }
    }

    /// Why the last download ended without the model, until another download starts.
    private(set) var lastError: ModelDownloadError?

    /// - Parameters:
    ///   - conditions: What the downloads read of the Mac: its disk and its network.
    ///   - preferences: Where the models the user stopped or deleted are remembered.
    ///   - onInstalled: Called with the model's folder when the model is there: at once for
    ///     one that is installed already, and after a download.
    ///   - onDeleted: Called after the model was deleted.
    ///   - beforeDeleting: Called with the model's folder just before its files are deleted.
    ///   The calls are made one after another, in the order of what they tell.
    init(
        package: ModelPackage, location: LibraryLocation, conditions: ModelDownloader.Conditions, preferences: Preferences,
        onInstalled: @escaping (URL) async -> Void, onDeleted: @escaping () async -> Void, beforeDeleting: @escaping (URL) -> Void = { _ in }
    ) {
        self.package = package
        self.location = location
        self.conditions = conditions
        self.preferences = preferences
        self.onInstalled = onInstalled
        self.onDeleted = onDeleted
        self.beforeDeleting = beforeDeleting
        if package.isInstalled(in: location) {
            state = .installed
            call { await onInstalled(package.directory(in: location)) }
        }
    }

    /// Downloads the model unless it is there or the user stopped or deleted it, and returns
    /// when the download in progress has ended, however it ended.
    func downloadAutomatically() async {
        if state == .notDownloaded, !preferences.stoppedModels.contains(package.identifier) { start() }
        while let task = downloadTask, state != .notDownloaded, state != .installed { await task.value }
    }

    /// Downloads the model, as the user asked.
    func download() {
        preferences.stoppedModels.remove(package.identifier)
        start()
    }

    /// Lets a download that waits for a network without limits go on over the network there is.
    func resume() {
        guard case .waiting(_, let wait) = state, wait == .constrainedNetwork || wait == .expensiveNetwork else { return }
        // The download starts again from the bytes that are there, allowed the network.
        allowsLimitedNetwork = true
        restartsAfterCancellation = true
        downloadTask?.cancel()
    }

    /// Stops the download. What has arrived stays, and the next download goes on from there.
    func cancelDownload() {
        preferences.stoppedModels.insert(package.identifier)
        // A resume just before does not start the download again.
        restartsAfterCancellation = false
        downloadTask?.cancel()
    }

    /// Deletes the model, and what a download of it left unfinished.
    func delete() {
        guard state == .installed else { return }
        preferences.stoppedModels.insert(package.identifier)
        let directory = package.directory(in: location)
        beforeDeleting(directory)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: directory.appendingPathExtension("download"))
        state = .notDownloaded
        call(onDeleted)
    }

    #if DEBUG || TESTABLE_BUILD
    /// Lets the stage and unit tests inspect a state without downloading,
    /// installing or deleting a model.
    func show(_ state: State, error: ModelDownloadError? = nil) {
        lastError = error
        self.state = state
    }
    #endif

    /// Waits for the model changes already announced to reach the index that uses it.
    func finishChanges() async {
        await lastCall?.value
    }

    /// Makes `callback` after the calls made before it have ended.
    @discardableResult
    private func call(_ callback: @escaping () async -> Void) -> Task<Void, Never> {
        let previous = lastCall
        let task = Task {
            await previous?.value
            await callback()
        }
        lastCall = task
        return task
    }

    private func start() {
        guard state == .notDownloaded else { return }
        lastError = nil
        state = .downloading(0)
        let downloader = ModelDownloader(conditions: conditions, allowsLimitedNetwork: allowsLimitedNetwork)
        let total = Double(max(package.byteCount, 1))
        downloadTask = Task { [package, location] in
            let progress = Task {
                while !Task.isCancelled {
                    let fraction = min(Double(downloader.receivedByteCount) / total, 1)
                    state = downloader.wait.map { .waiting(fraction, $0) } ?? (fraction < 1 ? .downloading(fraction) : .installing)
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            do {
                try await downloader.install(package, in: location)
                progress.cancel()
                allowsLimitedNetwork = false
                state = .installed
                await call { await self.onInstalled(package.directory(in: location)) }.value
            } catch {
                progress.cancel()
                if let error = error as? ModelDownloadError {
                    logger.error("Could not download \(package.identifier, privacy: .public): \(String(describing: error), privacy: .public)")
                    lastError = error
                } else if !(error is CancellationError) {
                    lastError = .failed(description: error.localizedDescription)
                }
                state = .notDownloaded
                // When the user stops the download of a new form of the model, the files of the
                // form before, which this version cannot use, go too: nothing else would offer
                // to delete them.
                if error is CancellationError, !restartsAfterCancellation, preferences.stoppedModels.contains(package.identifier),
                   package.holdsEarlierForm(in: location) {
                    try? FileManager.default.removeItem(at: package.directory(in: location))
                }
                if restartsAfterCancellation, error is CancellationError {
                    restartsAfterCancellation = false
                    start()
                } else {
                    allowsLimitedNetwork = false
                }
            }
        }
    }
}
