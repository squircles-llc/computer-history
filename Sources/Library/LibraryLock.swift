import Foundation

/// The hold of one open library on its folder.
///
/// A library has one writer: what it keeps in memory of its rows (`HashIndex`,
/// `ValueBlocks`) is true only while nothing else writes them, and two writers would each
/// store what the other already had. So a library takes its folder for itself when it is
/// opened, with the system's lock on the folder (`flock`), and a second one is refused
/// until the first is gone. The system gives the lock up when the process ends, however
/// it ends, so a library that stopped without notice holds nothing. A program that only
/// reads the database file is not held off.
nonisolated final class LibraryLock: Sendable {
    private let descriptor: Int32

    enum Failure: LocalizedError {
        /// Another library, in this process or another, has the folder.
        case held

        var errorDescription: String? { "The library’s folder is held by another open library." }
        var recoverySuggestion: String? { "The library is open in another copy of Computer History. Quit the other copy, then open this one again." }
    }

    /// Takes the folder, or throws `Failure.held` when an open library has it.
    init(directory: URL) throws {
        // Not passed on to a process this one starts, which would keep the lock after it.
        descriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // When this throws, `deinit` runs, because the descriptor is set: it is closed there,
        // once. Closed here as well, its number could be another file's by then.
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            throw code == EWOULDBLOCK ? Failure.held : POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }
}
