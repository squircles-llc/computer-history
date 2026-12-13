/// Nothing that records or opens a window may start before the library and
/// services are ready. Quitting gives migrations and repairs the same time
/// to finish as other work on disk. A later launch resumes unfinished work.
@MainActor final class AppLaunch {
    private(set) var pending: Task<Void, Never>?

    /// The quit question runs a modal loop. A launch completing inside it
    /// must neither start recording nor put another alert above the question.
    private var waiting: CheckedContinuation<Void, Never>?
    var isConfirmingQuit = false {
        didSet {
            if !isConfirmingQuit {
                waiting?.resume()
                waiting = nil
            }
        }
    }

    private func shouldContinue() async -> Bool {
        while isConfirmingQuit {
            await withCheckedContinuation { waiting = $0 }
        }
        return pending != nil
    }

    func start(
        open: @escaping () async throws -> Library,
        prepare: @escaping (Library) async throws -> AppServices,
        finish: @escaping (Result<AppServices, any Error>) -> Void
    ) {
        pending = Task {
            guard await shouldContinue() else { return }
            var library: Library?
            do {
                let opened = try await open()
                library = opened
                if await shouldContinue() {
                    let services = try await prepare(opened)
                    if await shouldContinue() {
                        pending = nil
                        finish(.success(services))
                        return
                    }
                    services.beginTermination()
                    await services.finishTermination()
                    return
                }
            } catch {
                try? await library?.close()
                guard await shouldContinue() else { return }
                pending = nil
                finish(.failure(error))
                return
            }
            try? await library?.close()
        }
    }

    /// Withdraw the request to start the app without cancelling the work on disk.
    func stop() -> Task<Void, Never>? {
        defer {
            pending = nil
            isConfirmingQuit = false
        }
        return pending
    }
}
