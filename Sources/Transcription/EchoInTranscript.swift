import Foundation

/// Decides whether the microphone's transcript of a window repeats what the Mac played in it,
/// which is when its echo is cleaned out (`EchoCancellation`).
///
/// The canceller is no help where the microphone did not hear the Mac in a way the transcriber
/// writes down, and is harm there: it also takes away some of what the user said, and room
/// sound, as earphones show, which leak a little of the Mac's sound into the microphone, steady
/// and too quiet to be written. An echo that matters is one whose words come out in the
/// microphone's transcript. So the test is that harm itself: the microphone's transcript holds,
/// in order, at least `fewestWords` of the words the Mac's own track was transcribed to over the
/// same time, and at least half of them. This is the app's own rule, not a published method.
/// Measured on recordings of real devices, it holds for none of 200 with earphones and for 82%
/// of 300 with speakers and nobody talking; where it does not hold there, the microphone's text
/// holds about 1% of the Mac's words.
///
/// Words are compared as the text's words in lower case, without punctuation; text in a
/// script written without spaces is compared character by character. Words in order are the
/// longest common subsequence of the two.
nonisolated enum EchoInTranscript {
    /// The fewest of the Mac's words the microphone must repeat: fewer is a chance match of
    /// common words.
    static let fewestWords = 3

    /// Whether `microphone`, the transcript of a window of the microphone, repeats `system`,
    /// the sentences the Mac's track was transcribed to over the same time.
    static func isRepeated(_ system: [String], in microphone: String) -> Bool {
        let played = system.flatMap(words(of:))
        let heard = words(of: microphone)
        let repeated = commonCount(played, heard)
        return repeated >= fewestWords && 2 * repeated >= played.count
    }

    /// The words of `text`, in lower case, without punctuation; each character of a script
    /// written without spaces is a word of its own.
    static func words(of text: String) -> [String] {
        var words: [String] = []
        var current = ""
        func endWord() {
            if !current.isEmpty { words.append(current) }
            current = ""
        }
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                if character.unicodeScalars.contains(where: isWrittenWithoutSpaces) {
                    endWord()
                    words.append(String(character))
                } else {
                    current.append(character)
                }
            } else if character == "'" {
                current.append(character)
            } else {
                endWord()
            }
        }
        endWord()
        return words
    }

    /// The length of the longest common subsequence of two lists of words.
    static func commonCount(_ first: [String], _ second: [String]) -> Int {
        guard !first.isEmpty, !second.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: second.count + 1)
        var current = previous
        for word in first {
            for (index, other) in second.enumerated() {
                current[index + 1] = word == other ? previous[index] + 1 : max(previous[index + 1], current[index])
            }
            swap(&previous, &current)
        }
        return previous[second.count]
    }

    /// Kana and the Han characters, which Chinese and Japanese are written in without spaces.
    private static func isWrittenWithoutSpaces(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value) || (0x3400...0x9FFF).contains(scalar.value)
    }
}
