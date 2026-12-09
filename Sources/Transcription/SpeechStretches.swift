/// Puts stretches of speech together into the pieces the model writes down at once.
///
/// The model takes a fixed window whatever the length of the sound, so a few words cost as
/// much as a full window, and a word cut at a window's edge is lost. Stretches that follow
/// each other are joined while the piece stays within `longest` samples, the way WhisperX
/// joins voice activity segments (Bain and others, 2023); a piece always ends in a pause.
nonisolated enum SpeechStretches {
    static func merge(_ stretches: [Range<Int>], longest: Int) -> [Range<Int>] {
        var pieces: [Range<Int>] = []
        for stretch in stretches {
            if let last = pieces.last, stretch.upperBound - last.lowerBound <= longest {
                pieces[pieces.count - 1] = last.lowerBound..<stretch.upperBound
            } else {
                pieces.append(stretch)
            }
        }
        return pieces
    }
}
