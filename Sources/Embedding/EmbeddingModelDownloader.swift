import CoreML
import CryptoKit
import Foundation
import Synchronization

/// Downloads an embedding model's files, checks them and compiles the model for this Mac.
nonisolated final class EmbeddingModelDownloader: NSObject, URLSessionTaskDelegate, Sendable {
    enum Failure: Error {
        /// A file did not have the size or checksum the model's description gives.
        case damagedFile(String)
    }

    private let currentTask = Mutex<URLSessionTask?>(nil)
    private let finishedByteCount = Atomic<Int64>(0)

    /// How many bytes have arrived so far, across all files.
    var receivedByteCount: Int64 {
        finishedByteCount.load(ordering: .relaxed) + (currentTask.withLock { $0?.countOfBytesReceived } ?? 0)
    }

    /// Downloads `model` and installs it in its folder under `location`. Files already
    /// downloaded by an interrupted attempt are kept and not fetched again.
    func install(_ model: EmbeddingModel, in location: LibraryLocation) async throws {
        let directory = model.directory(in: location)
        let staging = directory.appendingPathExtension("download")
        try await fetch(model.files, into: staging)
        let compiled = try await MLModel.compileModel(at: staging.appending(path: model.packagePath))
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.moveItem(at: compiled, to: EmbeddingModel.compiledModelURL(in: directory))
        try fileManager.moveItem(at: staging.appending(path: model.tokenizerPath), to: EmbeddingModel.tokenizerURL(in: directory))
        try? fileManager.removeItem(at: staging)
    }

    /// Downloads `files` into `directory` at their relative paths.
    func fetch(_ files: [EmbeddingModel.File], into directory: URL) async throws {
        let fileManager = FileManager.default
        for file in files {
            let destination = directory.appending(path: file.path)
            if Self.isIntact(destination, as: file) {
                finishedByteCount.add(file.byteCount, ordering: .relaxed)
                continue
            }
            try? fileManager.removeItem(at: destination)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let (downloaded, response) = try await URLSession.shared.download(from: file.url, delegate: self)
            currentTask.withLock { $0 = nil }
            if let response = response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
                throw URLError(.badServerResponse)
            }
            try fileManager.moveItem(at: downloaded, to: destination)
            guard Self.isIntact(destination, as: file) else {
                try? fileManager.removeItem(at: destination)
                throw Failure.damagedFile(file.path)
            }
            finishedByteCount.add(file.byteCount, ordering: .relaxed)
        }
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        currentTask.withLock { $0 = task }
    }

    private static func isIntact(_ url: URL, as file: EmbeddingModel.File) -> Bool {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64,
              size == file.byteCount else { return false }
        guard let expected = file.sha256 else { return true }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try? handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == expected
    }
}
