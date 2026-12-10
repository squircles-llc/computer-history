/// Takes the echo of a reference signal out of a microphone signal: what the microphone heard
/// of what the speakers played. This is the app's own interface to the engine that does it, so
/// the engine can be replaced without changing anything else.
///
/// The two signals are lined up in time, mono at `SoundTrack.sampleRate`. Where they come from
/// is the caller's: the stored tracks of a sound, moved into line by `EchoCancellation`, or
/// signals heard as they happen.
nonisolated protocol EchoCanceller: Sendable {
    /// Names the engine that cleaned a signal, stored with what was transcribed from it.
    var identifier: String { get }

    /// A run over signals that come in pieces, which starts with no memory of earlier sound.
    func run() -> any EchoCancellerRun
}

/// One run of an echo canceller: it keeps its memory of the signals from one piece to the next.
nonisolated protocol EchoCancellerRun: Sendable {
    /// The output that the signals given so far settle, from where the last output ended.
    /// `reference` is as long as `microphone`. Given in whole steps of
    /// `DTLNEchoCanceller.blockShift`, the output is as long as the input.
    mutating func process(_ microphone: ArraySlice<Float>, reference: ArraySlice<Float>) async throws -> [Float]

    /// The rest of the output when the signals end, up to the length of all that was given.
    mutating func finish() -> [Float]
}
