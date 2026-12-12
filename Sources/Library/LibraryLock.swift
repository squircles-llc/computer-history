import Foundation
import Synchronization

/// The hold of one open library on its folder.
///
/// A library has one writer: what it keeps in memory of its rows (`HashIndex`,
/// `ValueBlocks`) is true only while nothing else writes them, and two writers would each
/// store what the other already had. So a library takes its folder for itself when it is
/// opened, with the system's lock on the folder (`flock`), and a second one is refused
/// until the first gives it up. The library gives it up when it is closed (`release`), at a
/// moment its owner knows; the system gives it up when the process ends, however it ends,
/// so a library that stopped without notice holds nothing. A program that only reads the
/// database file is not held off.
nonisolated final class LibraryLock: Sendable {
    /// The open folder, until the lock is released.
    private let descriptor: Mutex<Int32>

    enum Failure: LocalizedError {
        /// Another library, in this process or another, has the folder.
        case held

        var errorDescription: String? { "The library’s folder is held by another open library." }
        var recoverySuggestion: String? { String(localized: "The library is open in another copy of \(LocalizedText.appName). Quit the other copy, then open this one again.", comment: "Under the alert that the app can’t open its library, when another copy of the app has it open. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.") }
    }

    /// Takes the folder, or throws `Failure.held` when an open library has it.
    init(directory: URL) throws {
        // Not passed on to a program this process runs, which would keep the lock after it.
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            // Closed here alone: the lock's only property is not set yet, so `deinit` does not run.
            close(descriptor)
            throw code == EWOULDBLOCK ? Failure.held : POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.descriptor = Mutex(descriptor)
    }

    /// Gives the folder up, at once. Once only.
    func release() {
        descriptor.withLock { descriptor in
            guard descriptor >= 0 else { return }
            // Unlocked before it is closed: closing ends the lock only when nothing else refers
            // to the open folder, and a process being started anywhere in this one refers to
            // every open file, `O_CLOEXEC` or not, until it runs its program.
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }
    }

    deinit {
        release()
    }
}
