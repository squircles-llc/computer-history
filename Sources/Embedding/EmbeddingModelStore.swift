import Foundation
import OSLog

extension Notification.Name {
    static let embeddingModelStateDidChange = Notification.Name("EmbeddingModelStore.stateDidChange")
}

/// Whether the embedding model is on this Mac, and the means to download or delete it.
///
/// Search works without the model, by matching words. With it, search also finds text that
/// means the same in other words. The store tells the semantic index when the model comes
/// and goes, and has it catch up on text recorded meanwhile.
final class EmbeddingModelStore {
    enum State: Equatable {
        case notDownloaded
        /// The fraction downloaded, from 0 to 1.
        case downloading(Double)
        /// Downloaded; the model is being compiled for this Mac.
        case installing
        case installed
    }

    let model: EmbeddingModel
    private let location: LibraryLocation
    private let index: SemanticIndex
    private var downloadTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "Embedding", category: "EmbeddingModelStore")

    private(set) var state: State = .notDownloaded {
        didSet {
            guard state != oldValue else { return }
            NotificationCenter.default.post(name: .embeddingModelStateDidChange, object: self)
        }
    }

    /// The last download's failure, until another download starts.
    private(set) var lastError: (any Error)?

    init(model: EmbeddingModel = .standard, location: LibraryLocation, index: SemanticIndex) {
        self.model = model
        self.location = location
        self.index = index
        if model.isInstalled(in: location) {
            state = .installed
            Task { await activate() }
        }
    }

    func download() {
        guard state == .notDownloaded else { return }
        lastError = nil
        state = .downloading(0)
        let downloader = EmbeddingModelDownloader()
        let total = Double(model.byteCount)
        downloadTask = Task { [model, location] in
            let progress = Task {
                while !Task.isCancelled {
                    let fraction = min(Double(downloader.receivedByteCount) / total, 1)
                    state = fraction < 1 ? .downloading(fraction) : .installing
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            do {
                try await downloader.install(model, in: location)
                progress.cancel()
                state = .installed
                await activate()
            } catch {
                progress.cancel()
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    logger.error("Could not download the search model: \(error.localizedDescription)")
                    lastError = error
                }
                state = .notDownloaded
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    /// Deletes the model. The vectors already made stay beside the library and are used
    /// again if the model is downloaded later.
    func delete() {
        guard state == .installed else { return }
        try? FileManager.default.removeItem(at: model.directory(in: location))
        state = .notDownloaded
        Task { await index.setModel(model, directory: nil) }
    }

    /// Has the index make vectors for text recorded since it last did.
    func indexPending() {
        guard state == .installed else { return }
        Task(priority: .utility) { await index.indexPending() }
    }

    private func activate() async {
        await index.setModel(model, directory: model.directory(in: location))
        indexPending()
    }
}
