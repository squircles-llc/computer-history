import Foundation

extension Notification.Name {
    /// Posted by a `SearchReadinessReader` when what it read changed.
    static let searchReadinessDidChange = Notification.Name("searchReadinessDidChange")
}

/// Reads how far the recordings are prepared for search, again and again while something
/// shows it, and keeps the last reading with the estimate of the time left.
@MainActor final class SearchReadinessReader {
    /// The last reading; nothing counted before the first.
    private(set) var readiness = SearchReadiness.checking
    private let read: () async -> IndexingProgress?
    private let clock: any Clock<Duration>
    private var estimate = SearchReadinessEstimate()
    private var reading: Task<Void, Never>?
    /// How often the counts are read again.
    private static let interval: Duration = .seconds(2)

    init(clock: any Clock<Duration>, read: @escaping () async -> IndexingProgress?) {
        self.read = read
        self.clock = clock
    }

    isolated deinit { reading?.cancel() }

    /// Reads now and every two seconds from now on.
    func start() {
        reading?.cancel()
        reading = Task { [weak self, clock] in
            while !Task.isCancelled, let read = self?.read {
                if let progress = await read() { self?.take(progress) }
                try? await clock.sleep(for: Self.interval)
            }
        }
    }

    func stop() {
        reading?.cancel()
        reading = nil
    }

    /// Takes a reading of the indexes; readings that follow each other give the estimate
    /// of the time left.
    func take(_ progress: IndexingProgress, at date: Date = .now) {
        let (seconds, isEstimating) = estimate.update(progress, at: date)
        let new = SearchReadiness(progress, secondsRemaining: seconds, isEstimating: isEstimating)
        guard new != readiness else { return }
        readiness = new
        NotificationCenter.default.post(name: .searchReadinessDidChange, object: self)
    }
}
