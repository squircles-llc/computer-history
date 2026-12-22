import Foundation

/// One recorded track of sound over one stretch in which it held sound: what one app
/// played, what the Mac played for no app, or what the microphones heard (`SoundTrack`).
nonisolated struct SoundRecord: Sendable, Equatable {
    let id: Int64
    let track: SoundTrack
    /// The file's path in the library's sound folder.
    let relativePath: String
    /// Which track of the file it is: 0, or 1 for the microphones of sound recorded before
    /// each app had a track of its own, whose file holds the Mac's sound first.
    var trackIndex = 0
    let startDate: Date
    /// `nil` while the file is being written.
    var endDate: Date?
}

/// A stretch of a recorded sound that was transcribed as a whole, or not.
nonisolated struct SoundStretch: Sendable, Equatable {
    let track: SoundTrack
    var startDate: Date
    /// `nil` while the sound is being recorded.
    var endDate: Date?
    /// `read` when its words are held, if any were said. The words of a stretch that waits
    /// can still be those of an earlier transcription, or missing.
    let textState: TextState
}

/// What the file of a finished sound holds.
nonisolated enum SoundContent: Sendable, Equatable {
    case sound(duration: TimeInterval, byteCount: Int64)
    /// The file is gone, or no sound of it reached the disk.
    case nothing
}

/// One stretch of speech heard in a sound, with what was said.
nonisolated struct HeardSpeech: Sendable, Equatable {
    let startDate: Date
    let endDate: Date
    let text: String
    /// How far, in seconds, the true start and end may lie from the stored ones: zero when
    /// its words were timed, the length of its window when it is placed over the window.
    var resolution: TimeInterval = 0
    /// The echo canceller that the sound it was transcribed from went through, if it did.
    var echoCanceller: String?
}

/// The value of a span of kind `speech`. Its identifier is the kind of its sound's track
/// (`SoundTrack.kind`).
nonisolated struct SpeechValue: Codable, Sendable, Equatable {
    /// The row of the reading that holds what was said.
    var reading: Int64
    /// The row of the sound it was heard in.
    var sound: Int64
    /// What wrote it: the models' files and the app's code (`Provenance`). Speech stored
    /// before provenances were recorded has only the models' identifier.
    var provenance: String
    /// The echo canceller that took the Mac's own sound out of the microphone's before this
    /// was transcribed; absent where the sound was transcribed as it was recorded.
    var echoCanceller: String?
    /// The app that played it, for speech of an app's track: so that a search kept to some
    /// apps finds it as it finds their windows (`WindowCondition`).
    var bundleID: String?
}

/// A sound of an earlier run that is left open, with the attempts to measure its file that failed.
nonisolated struct SoundLeftUnended: Sendable {
    let record: SoundRecord
    var attempts: MeasuringAttempts
}
