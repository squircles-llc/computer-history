import Foundation
import RegexBuilder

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
    /// The index of the entries' words: made from the database, never the only copy of anything.
    var wordIndexDirectory: URL { directory.appending(path: "WordIndex", directoryHint: .isDirectory) }

    /// The vectors, by what they are the vectors of. Each kind has one folder, named by the
    /// provenance of its vectors.
    var vectorsDirectory: URL { directory.appending(path: "Vectors", directoryHint: .isDirectory) }
    var entryVectorsDirectory: URL { vectorsDirectory.appending(path: "Entries", directoryHint: .isDirectory) }
    var pictureVectorsDirectory: URL { vectorsDirectory.appending(path: "Pictures", directoryHint: .isDirectory) }

    func entryVectorsDirectory(for provenance: Provenance) -> URL {
        entryVectorsDirectory.appending(path: provenance.description, directoryHint: .isDirectory)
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

    /// A new file for a chunk written again, beside its first. A chunk is never written again
    /// in place: a reader that has the file open, or looked up which frame is where in it,
    /// goes on reading the file it found until the file is removed.
    func chunkRelativePath(rewriting relativePath: String, id: Int64) -> String {
        let folder = (relativePath as NSString).deletingLastPathComponent
        let name = Self.fileName(id: id, pathExtension: "mov")
        return folder.isEmpty ? name : "\(folder)/\(name)"
    }

    /// A chunk's file by its path in the library's folder, as files to remove are named.
    func pathInLibrary(ofChunk relativePath: String) -> String {
        "\(chunksDirectory.lastPathComponent)/\(relativePath)"
    }

    /// A sound's file by its path in the library's folder, as files to remove are named.
    func pathInLibrary(ofSound relativePath: String) -> String {
        "\(soundsDirectory.lastPathComponent)/\(relativePath)"
    }

    /// SQLite can reuse a row identifier while the previous file still awaits removal.
    private static func fileName(id: Int64, pathExtension: String) -> String {
        "\(id)-\(UUID().uuidString.lowercased()).\(pathExtension)"
    }

    /// Files are grouped by month and day so no directory grows without bound.
    private static func relativePath(id: Int64, startDate: Date, pathExtension: String) -> String {
        let components = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: startDate)
        let month = String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
        let day = String(format: "%02d", components.day ?? 0)
        return "\(month)/\(day)/\(fileName(id: id, pathExtension: pathExtension))"
    }

    /// Whether `path`, in the library's folder, has a name the library gives its movies or its
    /// sounds, in the folder of that kind: the row's number and a UUID, or the row's number
    /// alone as earlier versions named them.
    func isRecordingFile(atPath path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 1, let name = parts.last else { return false }
        let pathExtension: String
        switch String(parts[0]) {
        case chunksDirectory.lastPathComponent: pathExtension = "mov"
        case soundsDirectory.lastPathComponent: pathExtension = "m4a"
        default: return false
        }
        return name.wholeMatch(of: Self.recordingFileName(pathExtension: pathExtension)) != nil
    }

    private static func recordingFileName(pathExtension: String) -> Regex<Substring> {
        let hex = CharacterClass.anyOf("0123456789abcdef")
        return Regex {
            OneOrMore(.digit)
            Optionally {
                "-"; Repeat(hex, count: 8); "-"; Repeat(hex, count: 4); "-"; Repeat(hex, count: 4); "-"; Repeat(hex, count: 4); "-"
                Repeat(hex, count: 12)
            }
            "." + pathExtension
        }.asciiOnlyDigits()
    }

    /// The day in which the file at `path` began, read from its folders as `relativePath`
    /// writes them; `nil` when they do not name one.
    func dayOfRecordingFile(atPath path: String) -> DateInterval? {
        let parts = path.split(separator: "/")
        guard parts.count >= 4 else { return nil }
        let month = parts[parts.count - 3].split(separator: "-"), day = parts[parts.count - 2]
        guard month.count == 2, month[0].count == 4, month[1].count == 2, day.count == 2,
              let year = Int(month[0]), let monthNumber = Int(month[1]), let dayNumber = Int(day) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        let components = DateComponents(year: year, month: monthNumber, day: dayNumber)
        guard components.isValidDate(in: calendar), let start = calendar.date(from: components) else { return nil }
        return calendar.dateInterval(of: .day, for: start)
    }
}
