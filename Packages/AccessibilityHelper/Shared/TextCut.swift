/// Cuts a text for a message: at a number of characters, and at a number of UTF-16 code
/// units, which is what a message's length goes by. One character can be many units, so
/// the number of characters alone does not bound a message.
nonisolated enum TextCut {
    /// The longest start of `text` of at most `characters` characters and `units` UTF-16
    /// code units, and whether that is less than the whole text.
    static func start(of text: String, characters: Int, units: Int) -> (text: Substring, isCut: Bool) {
        // A text has no more characters than units, so most texts are known to fit at once.
        let whole = text.utf16.count
        if whole <= characters, whole <= units { return (text[...], false) }
        var index = text.startIndex
        var characterCount = 0, unitCount = 0
        while index < text.endIndex, characterCount < characters {
            let next = text.index(after: index)
            let size = text[index..<next].utf16.count
            guard unitCount + size <= units else { break }
            unitCount += size
            characterCount += 1
            index = next
        }
        return (text[text.startIndex..<index], index < text.endIndex)
    }
}
