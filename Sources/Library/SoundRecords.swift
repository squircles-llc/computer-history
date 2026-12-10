import Foundation

/// One sound file: what the Mac played and what it heard over one stretch in which there
/// was sound, one track for each source.
nonisolated struct SoundRecord: Sendable, Equatable {
    let id: Int64
    let relativePath: String
    let startDate: Date
    /// `nil` while the file is being written.
    var endDate: Date?
}

/// A window of a track of a sound that was transcribed, in samples from the sound's start.
nonisolated struct TranscribedWindow: Sendable, Equatable {
    let track: SoundTrack
    let range: Range<Int>
}

/// One stretch of speech heard on one track of a sound, with what was said.
nonisolated struct HeardSpeech: Sendable, Equatable {
    let track: SoundTrack
    let startDate: Date
    let endDate: Date
    let text: String
    /// How far, in seconds, the true start and end may lie from the stored ones: zero when
    /// its words were timed, the length of its window when it is placed over the window.
    var resolution: TimeInterval = 0
    /// The echo canceller that the sound it was transcribed from went through, if it did.
    var echoCanceller: String?
}

/// The value of a span of kind `speech`.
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
}
