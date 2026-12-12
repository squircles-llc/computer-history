import Synchronization

/// A pass can be invalidated while the importer is reading a file or the library is
/// inserting rows. Only the release of the batch's savepoint must exclude a change.
nonisolated final class ImportRevision: Sendable {
    private let revision = Mutex(0)

    var current: Int { revision.withLock { $0 } }

    func invalidate(enqueue: () -> Void = {}) {
        revision.withLock {
            $0 += 1
            enqueue()
        }
    }

    func check(_ expected: Int) throws {
        guard expected == current else { throw CancellationError() }
    }

    func commit(_ expected: Int, _ release: () throws -> Void) throws {
        try revision.withLock { current in
            guard expected == current else { throw CancellationError() }
            try release()
        }
    }
}
