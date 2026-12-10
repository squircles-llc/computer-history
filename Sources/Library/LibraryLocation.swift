import Foundation

/// Where the library keeps its database, its movie chunks and its sound files on disk.
nonisolated struct LibraryLocation: Sendable {
    let directory: URL

    /// The folder named after the app's bundle identifier in Application Support, so each build
    /// identity (the installed app, a Debug build) has its own library.
    static var standard: LibraryLocation {
        #if DEBUG
        // The UI tests give each launch a fresh library of its own.
        if let path = ProcessInfo.processInfo.environment[directoryEnvironmentKey] {
            return LibraryLocation(directory: URL(filePath: path, directoryHint: .isDirectory))
        }
        #endif
        guard let identifier = Bundle.main.bundleIdentifier else {
            preconditionFailure("The library's folder is named after the bundle identifier, and this process has none.")
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return LibraryLocation(directory: support.appending(path: identifier, directoryHint: .isDirectory))
    }

    #if DEBUG
    /// The environment variable that names the library's folder in a Debug build.
    static let directoryEnvironmentKey = "LIBRARY_DIRECTORY"
    #endif

    var databaseURL: URL { directory.appending(path: "Library.sqlite") }
    var chunksDirectory: URL { directory.appending(path: "Chunks", directoryHint: .isDirectory) }
    /// The index of the passages' words: made from the database, never the only copy of anything.
    var wordIndexDirectory: URL { directory.appending(path: "WordIndex", directoryHint: .isDirectory) }

    /// The vectors, by what they are the vectors of. Each kind has one folder, named by the
    /// provenance of its vectors.
    var vectorsDirectory: URL { directory.appending(path: "Vectors", directoryHint: .isDirectory) }
    var passageVectorsDirectory: URL { vectorsDirectory.appending(path: "Passages", directoryHint: .isDirectory) }
    var pictureVectorsDirectory: URL { vectorsDirectory.appending(path: "Pictures", directoryHint: .isDirectory) }

    func passageVectorsDirectory(for provenance: Provenance) -> URL {
        passageVectorsDirectory.appending(path: provenance.description, directoryHint: .isDirectory)
    }

    /// The sound files, grouped like the chunks.
    var soundsDirectory: URL { directory.appending(path: "Sounds", directoryHint: .isDirectory) }

    func chunkURL(relativePath: String) -> URL {
        chunksDirectory.appending(path: relativePath)
    }

    func soundURL(relativePath: String) -> URL {
        soundsDirectory.appending(path: relativePath)
    }

    func chunkRelativePath(id: Int64, startDate: Date) -> String {
        Self.relativePath(id: id, startDate: startDate, pathExtension: "mov")
    }

    func soundRelativePath(id: Int64, startDate: Date) -> String {
        Self.relativePath(id: id, startDate: startDate, pathExtension: "m4a")
    }

    /// Files are grouped by month and day so no directory grows without bound.
    private static func relativePath(id: Int64, startDate: Date, pathExtension: String) -> String {
        let components = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: startDate)
        let month = String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
        let day = String(format: "%02d", components.day ?? 0)
        return "\(month)/\(day)/\(id).\(pathExtension)"
    }
}
