import CoreAudio

/// Records what the Mac plays, a source at a time: each app's processes, and the processes
/// that work for no app (`SoundSource`). `SystemSoundTaps` is the real one.
protocol SystemSoundInput: AnyObject {
    /// What gets the samples of each source: mono samples, their rate, and the host time of the first.
    typealias Sink = @Sendable (_ source: SoundSource, _ samples: [Float], _ sampleRate: Double, _ hostTime: UInt64) -> Void

    /// Starts recording the processes of each source, or starts again without a gap when it
    /// runs: what was recorded before a moment comes from the input as it was, and what
    /// was recorded after from the input made again.
    /// - Parameter onChange: Called when the input is to be started again.
    func start(_ processes: [SoundSource: [AudioObjectID]], sink: @escaping Sink, onChange: @escaping @MainActor () -> Void) throws
    /// Records the processes of each source from now on, without a gap in any source that
    /// goes on. A source that is not given is no longer recorded.
    func assign(_ processes: [SoundSource: [AudioObjectID]]) throws
    func stop()
}
