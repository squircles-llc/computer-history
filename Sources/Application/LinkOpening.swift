import Foundation

/// Opens links one after another: only the moment of the link opened last is shown, and the
/// search for the moment of an earlier one is cancelled. A search can take several turns of
/// the library, so an earlier link could otherwise be found after a later one.
@MainActor final class LinkOpening {
    private var latest: Task<Void, Never>?

    /// Looks for the moment with `find`, and gives what it found to `show` unless another link
    /// was opened meanwhile. The task ends once it was shown or given up.
    @discardableResult
    func open(find: @escaping @Sendable () async throws -> Date?, show: @escaping @MainActor (Result<Date?, any Error>) -> Void) -> Task<Void, Never> {
        latest?.cancel()
        let task = Task {
            let found: Result<Date?, any Error>
            do { found = .success(try await find()) } catch { found = .failure(error) }
            guard !Task.isCancelled else { return }
            show(found)
        }
        latest = task
        return task
    }
}
