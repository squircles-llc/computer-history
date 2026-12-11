/// Where the app waits for the samples of a movie or sound file it reads back.
///
/// An asset reader gives its next sample from a call that waits for it
/// (`AVAssetReaderOutput.Provider.next()`): the call holds its thread until the sample is
/// read and decoded, on a thread of the tasks' shared pool wherever it is called from, and
/// the reading itself is done on the system's shared queues. As many readers waiting at
/// once as the Mac has cores therefore stop each other and every task for good
/// (`QueueTaskExecutor`).
///
/// So every reader waits inside `run`: on one thread that is the readers' own, one reader
/// at a time. A reader that is no longer wanted is cancelled by whoever asked for it, which
/// ends its wait.
nonisolated enum AssetReading {
    private static let executor = QueueTaskExecutor(label: "Library.AssetReading")

    /// Runs `read`, and the waits of the asset reader in it, on the readers' thread.
    static func run<Value, Failure: Error>(_ read: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        try await withTaskExecutorPreference(executor, operation: read)
    }
}
