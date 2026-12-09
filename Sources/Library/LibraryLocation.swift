import Foundation

/// Where the library keeps its database and movie chunks on disk.
nonisolated struct LibraryLocation: Sendable {
    let directory: URL

    static var standard: LibraryLocation {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let identifier = Bundle.main.bundleIdentifier ?? "llc.squircles.computer-history"
        return LibraryLocation(directory: support.appending(path: identifier, directoryHint: .isDirectory))
    }

    var databaseURL: URL { directory.appending(path: "Library.sqlite") }
    var chunksDirectory: URL { directory.appending(path: "Chunks", directoryHint: .isDirectory) }
    /// The index of the passages' words: made from the database, never the only copy of anything.
    var wordIndexDirectory: URL { directory.appending(path: "WordIndex", directoryHint: .isDirectory) }

    /// The vectors of the passages, in one folder for each model that made some.
    var vectorsDirectory: URL { directory.appending(path: "Vectors", directoryHint: .isDirectory) }

    func vectorsDirectory(forModel identifier: String) -> URL {
        vectorsDirectory.appending(path: identifier, directoryHint: .isDirectory)
    }

    func chunkURL(relativePath: String) -> URL {
        chunksDirectory.appending(path: relativePath)
    }

    /// Chunks are grouped by month and day so no directory grows without bound.
    func chunkRelativePath(id: Int64, startDate: Date) -> String {
        let components = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: startDate)
        let month = String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
        let day = String(format: "%02d", components.day ?? 0)
        return "\(month)/\(day)/\(id).mov"
    }
}
