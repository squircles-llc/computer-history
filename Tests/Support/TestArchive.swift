import AppleArchive
import CryptoKit
import Foundation
import System
@testable import App

/// Apple Archives made in a test, in the form the models are published in: entry types, paths
/// and data only, compressed with LZFSE.
nonisolated enum TestArchive {
    /// Writes `files`, at their paths, into a folder, and the folder's contents into an archive.
    static func make(_ files: [String: Data], at archive: URL) throws {
        let folder = archive.deletingLastPathComponent().appending(path: "contents-\(UUID().uuidString)")
        for (path, data) in files {
            let url = folder.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        try make(contentsOf: folder, at: archive)
    }

    static func make(contentsOf folder: URL, at archive: URL) throws {
        guard let file = ArchiveByteStream.fileStream(
            path: FilePath(archive.path), mode: .writeOnly, options: [.create, .truncate], permissions: FilePermissions(rawValue: 0o644)
        ), let compression = ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file),
            let encoder = ArchiveStream.encodeStream(writingTo: compression), let keys = ArchiveHeader.FieldKeySet("TYP,PAT,DAT")
        else { throw CocoaError(.fileWriteUnknown) }
        try encoder.writeDirectoryContents(archiveFrom: FilePath(folder.path), keySet: keys)
        try encoder.close()
        try compression.close()
        try file.close()
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The description of an archive whose bytes are `data`, served at `url`.
    static func description(of data: Data, at url: URL, unpackedByteCount: Int64, sha256: String? = nil) -> ModelPackage.Archive {
        ModelPackage.Archive(url: url, byteCount: Int64(data.count), sha256: sha256 ?? Self.sha256(data), unpackedByteCount: unpackedByteCount)
    }
}
