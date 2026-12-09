import Foundation

/// Why a model could not be downloaded, in the terms the user is told.
nonisolated enum ModelDownloadError: Error, Equatable, Sendable {
    /// The disk has less room than the download and the installed model take, in bytes.
    case insufficientSpace(needed: Int64, available: Int64)
    /// The source could not be reached, after waiting and trying again.
    case unreachable
    /// The source answered that it does not have the file or cannot give it, with this status.
    case unavailable(status: Int)
    /// A file that arrived whole is not the file the model's description names.
    case damaged(path: String)
    /// Something else went wrong, such as a file that could not be written.
    case failed(description: String)
}
