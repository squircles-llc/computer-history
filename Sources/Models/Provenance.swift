import CryptoKit
import Foundation

/// What made data the app stores from a model: the model's identifier, one SHA-256 of the
/// files that make what is stored, and the version of the app's code that runs them.
///
/// Whatever the app stores from a model, it keeps under this name, as a search engine keeps
/// an index under the version of the pipeline that built it. A vector can so be traced to the
/// exact files and code that made it. New files, even under the same identifier, or a new
/// processing version make everything stored under the old name be made again; what was stored goes at once, or
/// stays until its replacement is there (pictures of another finder, `PictureProvenance`; text and speech).
///
/// The digest is the SHA-256 of the lines `shasum -a 256` prints for the files, in the
/// order of their paths, so it can be checked from the command line in the model's folder:
/// `find <products> -type f ! -name coremldata.bin | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256`.
nonisolated struct Provenance: Sendable, Equatable, CustomStringConvertible {
    let identifier: String
    /// The SHA-256 of the files, as 64 lower-case hexadecimal digits.
    let digest: String
    /// The version of the code between the model's files and what is stored, which is raised
    /// whenever that code changes what is stored (`TextEmbedder.processingVersion`,
    /// `PictureEncoder.vectorsVersion`, `SpeechIndexer.processingVersion`).
    let processingVersion: Int

    var description: String { "\(identifier)-\(digest)-processing\(processingVersion)" }

    /// What the digests of a model's files were made from, kept in the model's folder, so
    /// that a file is read again only when it changed.
    private struct Record: Codable {
        struct File: Codable, Equatable {
            let size: Int64
            let modified: TimeInterval
            let inode: UInt64
            let sha256: String
        }

        var files: [String: File] = [:]
    }

    private static let recordName = "FileDigests.json"
    /// Core ML writes into this file of a compiled model bytes that differ each time the
    /// same package is compiled. What the model computes is in its other files.
    private static let unstableName = "coremldata.bin"

    /// The provenance of what the products named, in the model's folder, make with the code
    /// of `processingVersion`. A file is read whole the first time and whenever its size, its
    /// date of change or its inode differ from what the record in the folder says; otherwise
    /// its digest comes from the record.
    @concurrent
    static func make(identifier: String, products: [String], in directory: URL, processingVersion: Int) async throws -> Provenance {
        let recordURL = directory.appending(path: recordName)
        let old = (try? JSONDecoder().decode(Record.self, from: Data(contentsOf: recordURL))) ?? Record()
        // Another provenance can be made from other products in the same folder: their digests stay.
        var new = Record(files: old.files.filter { path, _ in !products.contains { path == $0 || path.hasPrefix($0 + "/") } })
        var lines = ""
        for path in try files(of: products, in: directory) {
            let url = directory.appending(path: path).resolvingSymlinksInPath()
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = (attributes[.size] as? NSNumber)?.int64Value, let modified = attributes[.modificationDate] as? Date,
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            else { throw CocoaError(.fileReadUnknown) }
            // The file as it is now, with the digest it had when it was last read.
            let seen = Record.File(size: size, modified: modified.timeIntervalSinceReferenceDate, inode: inode, sha256: old.files[path]?.sha256 ?? "")
            var file = seen
            if old.files[path] != seen {
                guard let sha256 = ModelDownloader.sha256(of: url) else { throw CocoaError(.fileReadUnknown) }
                file = Record.File(size: size, modified: seen.modified, inode: inode, sha256: sha256)
            }
            new.files[path] = file
            lines += "\(file.sha256)  \(path)\n"
        }
        if new.files != old.files {
            // Only a time saver: without the record every file is read again next time.
            try? JSONEncoder().encode(new).write(to: recordURL, options: .atomic)
        }
        let digest = SHA256.hash(data: Data(lines.utf8)).map { String(format: "%02x", $0) }.joined()
        return Provenance(identifier: identifier, digest: digest, processingVersion: processingVersion)
    }

    /// The paths, relative to the model's folder and in byte order, of the regular files
    /// the products consist of. A product may be a link to the folder or file it names.
    private static func files(of products: [String], in directory: URL) throws -> [String] {
        let manager = FileManager.default
        var paths: [String] = []
        for product in products {
            let path = directory.appending(path: product).resolvingSymlinksInPath().path
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: path, isDirectory: &isDirectory) else { throw CocoaError(.fileReadNoSuchFile) }
            guard isDirectory.boolValue else {
                paths.append(product)
                continue
            }
            for subpath in try manager.subpathsOfDirectory(atPath: path) where (subpath as NSString).lastPathComponent != unstableName {
                if try manager.attributesOfItem(atPath: path + "/" + subpath)[.type] as? FileAttributeType == .typeRegular {
                    paths.append(product + "/" + subpath)
                }
            }
        }
        return paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}
