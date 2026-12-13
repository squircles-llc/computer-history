import Foundation

extension Notification.Name {
    /// Posted by a `SearchReadinessReader` when what it read changed.
    static let searchReadinessDidChange = Notification.Name("searchReadinessDidChange")
}

/// Reads how far the recordings are prepared for search, again and again while something
/// shows it, and keeps the last reading.
@MainActor final class SearchReadinessReader {
    /// The last reading; nothing counted before the first.
    private(set) var readiness = SearchReadiness.checking
    private let read: () async -> IndexingProgress?
    private let clock: any Clock<Duration>
    private var reading: Task<Void, Never>?
    private let missingModels: () -> Set<SearchReadiness.Kind>
    private var missing = Set<SearchReadiness.Kind>()
    private var observers: [any NSObjectProtocol] = []
    /// How often the counts are read again.
    private static let interval: Duration = .seconds(2)

    init(
        clock: any Clock<Duration>, models: [ModelStore] = [], missingModels: @escaping () -> Set<SearchReadiness.Kind> = { [] },
        read: @escaping () async -> IndexingProgress?
    ) {
        self.missingModels = missingModels
        self.read = read
        self.clock = clock
        for model in models {
            observers.append(NotificationCenter.default.addObserver(forName: .modelStateDidChange, object: model, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.missingModels() != self.missing else { return }
                    if self.reading != nil { self.start() } else { self.take(nil) }
                }
            })
        }
    }

    isolated deinit {
        reading?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Reads now and every two seconds from now on.
    @discardableResult
    func start() -> Task<Void, Never> {
        reading?.cancel()
        // Keep the last count while refreshing the same indexes. A different set of
        // models changes which counts belong in the total.
        if missingModels() != missing { take(nil) }
        let task = Task { [weak self, clock] in
            while !Task.isCancelled, let read = self?.read {
                let progress = await read()
                guard !Task.isCancelled else { return }
                self?.take(progress)
                try? await clock.sleep(for: Self.interval)
            }
        }
        reading = task
        return task
    }

    func stop() {
        reading?.cancel()
        reading = nil
    }

    /// Takes a reading of the indexes.
    func take(_ progress: IndexingProgress?, missing: Set<SearchReadiness.Kind>? = nil) {
        self.missing = missing ?? missingModels()
        let new = SearchReadiness(progress, missing: self.missing)
        guard new != readiness else { return }
        readiness = new
        NotificationCenter.default.post(name: .searchReadinessDidChange, object: self)
    }
}
