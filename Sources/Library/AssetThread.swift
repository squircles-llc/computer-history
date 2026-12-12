/// Where the app makes the calls of AVFoundation's asset readers and writers, and of the
/// compression sessions that encode for them, that wait inside themselves.
///
/// An asset reader gives its next sample from a call that waits for it
/// (`AVAssetReaderOutput.Provider.next()`), and an asset writer starts its encoders and
/// ends its session (`startWriting`, `endSession(atSourceTime:)`) with calls that wait for
/// them: ending a session waits until the encoder has given every frame it holds, behind a
/// lock that all the writers of a process share. A compression session waits in the same
/// way to take a frame while its encoder is full, and to give every frame it holds
/// (`VTCompressionSessionCompleteFrames`). Each holds the thread it is called on, a
/// thread of the tasks' shared pool wherever it is called from, while the work is done on
/// the system's own threads. As many such calls at once as the Mac has cores therefore stop
/// each other and every task (`QueueTaskExecutor`).
///
/// So every such call is made inside `run`: readers on one thread that is theirs, writers on
/// another, one call at a time on each. Readers and writers do not wait for each other: a
/// seal that the overlay waits for does not wait behind a minute of sound being read.
nonisolated enum AssetThread {
    /// The thread of the asset readers (`ChunkFrames`, `SoundFileReader`). A reader that is no
    /// longer wanted is cancelled by whoever asked for it, which ends its wait.
    case reading
    /// The thread of the asset writers (`ChunkWriter`, `SoundFileWriter`).
    case writing

    private static let readingExecutor = QueueTaskExecutor(label: "Library.AssetThread.reading")
    private static let writingExecutor = QueueTaskExecutor(label: "Library.AssetThread.writing")

    /// Runs `work`, and the waits of the readers or writers in it, on this thread, at the
    /// priority of the task that runs it, and at any it is raised to meanwhile.
    func run<Value, Failure: Error>(_ work: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        let executor = switch self {
        case .reading: Self.readingExecutor
        case .writing: Self.writingExecutor
        }
        // The runtime tells no executor of a raise (`QueueTaskExecutor`).
        return try await withTaskPriorityEscalationHandler { () async throws(Failure) -> Value in
            try await withTaskExecutorPreference(executor, operation: work)
        } onPriorityEscalated: { _, priority in
            executor.raise(to: priority)
        }
    }
}
