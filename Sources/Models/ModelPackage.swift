import Foundation

/// What a model is on disk and where its files come from.
///
/// No model is part of the app. A model is in use when its products are in its folder under
/// the library's folder. It is downloaded as one or more archives, which unpacked side by side
/// make that folder (`ModelDownloader`).
nonisolated struct ModelPackage: Sendable {
    /// One file of the download: an Apple Archive that holds products of the model at their
    /// names in the model's folder.
    struct Archive: Sendable, Equatable {
        let url: URL
        let byteCount: Int64
        /// The SHA-256 of the file's bytes, as lower-case hexadecimal digits.
        let sha256: String
        /// The bytes that the products in it take on disk once unpacked.
        let unpackedByteCount: Int64

        /// The file's name, which it keeps while it is downloaded.
        var name: String { url.lastPathComponent }
    }

    /// Names the model and its folder.
    let identifier: String
    /// The names in the model's folder that make it complete.
    let productNames: [String]
    let archives: [Archive]
    /// What an earlier form of the model, which this version cannot use, has in its folder
    /// in place of `productNames`.
    var earlierProductNames: [String] = []

    /// The bytes downloaded for the model.
    var byteCount: Int64 { archives.reduce(0) { $0 + $1.byteCount } }
    /// The bytes the installed model takes.
    var unpackedByteCount: Int64 { archives.reduce(0) { $0 + $1.unpackedByteCount } }

    /// The folder an installed model lives in, under the library's folder.
    func directory(in location: LibraryLocation) -> URL {
        location.directory.appending(path: "Models/\(identifier)", directoryHint: .isDirectory)
    }

    /// Whether the folder holds an earlier form of the model, and not this one.
    func holdsEarlierForm(in location: LibraryLocation) -> Bool {
        let directory = directory(in: location)
        return !isInstalled(in: location) && earlierProductNames.contains { FileManager.default.fileExists(atPath: directory.appending(path: $0).path) }
    }

    func isInstalled(in location: LibraryLocation) -> Bool {
        let directory = directory(in: location)
        return productNames.allSatisfy { FileManager.default.fileExists(atPath: directory.appending(path: $0).path) }
    }
}
