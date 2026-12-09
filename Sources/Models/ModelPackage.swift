import Foundation

/// What a model is on disk and, when it can be downloaded, where its files come from.
///
/// No model is part of the app. A model is in use when its products are in its folder
/// under the library's folder, however they got there.
nonisolated struct ModelPackage: Sendable {
    /// One file to download, as its source publishes it.
    struct File: Sendable, Equatable {
        /// Where the file is, relative to the source and in the download.
        let path: String
        let byteCount: Int64
        /// The SHA-256 of the file's bytes, as lower-case hexadecimal digits.
        let sha256: String
    }

    /// One thing the installed model consists of, made from the download.
    struct Product: Sendable, Equatable {
        /// The name in the model's folder.
        let name: String
        /// The file or Core ML package in the download that it is made from.
        let path: String
        /// Whether it is a Core ML package to compile for this Mac, or a file to keep as it is.
        let isCompiled: Bool
    }

    /// Where the model's files come from. This is the one place that names the source.
    struct Download: Sendable {
        /// The address the files' paths are relative to.
        let source: URL
        let files: [File]
        let products: [Product]

        var byteCount: Int64 { files.reduce(0) { $0 + $1.byteCount } }

        func url(of file: File) -> URL { source.appending(path: file.path) }
    }

    /// Names the model and its folder.
    let identifier: String
    /// The names in the model's folder that make it complete.
    let productNames: [String]
    /// Absent while no source publishes the model's files.
    let download: Download?

    /// The folder an installed model lives in, under the library's folder.
    func directory(in location: LibraryLocation) -> URL {
        location.directory.appending(path: "Models/\(identifier)", directoryHint: .isDirectory)
    }

    func isInstalled(in location: LibraryLocation) -> Bool {
        let directory = directory(in: location)
        return productNames.allSatisfy { FileManager.default.fileExists(atPath: directory.appending(path: $0).path) }
    }
}
