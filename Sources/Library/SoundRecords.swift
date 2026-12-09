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

/// One stretch of speech heard on one track of a sound, with what was said.
nonisolated struct HeardSpeech: Sendable, Equatable {
    let track: SoundTrack
    let startDate: Date
    let endDate: Date
    let text: String
}

/// The value of a span of kind `speech`.
nonisolated struct SpeechValue: Codable, Sendable, Equatable {
    /// The row of the reading that holds what was said.
    var reading: Int64
    /// The row of the sound it was heard in.
    var sound: Int64
    /// The identifier of the model that wrote it.
    var model: String
}
