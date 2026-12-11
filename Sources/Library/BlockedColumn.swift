/// A value of the rows of a table that is kept apart from them (`ValueBlocks`): in a table
/// of the values of new rows, and after that in blocks of the values of neighbouring rows.
nonisolated struct BlockedColumn: Sendable {
    /// The table of the values of the rows that are new: `id`, the row, and the value.
    let recent: String
    /// The name of the value's column in `recent`.
    let value: String
    /// The table of blocks: `firstID`, the first row whose value the block holds, and `data`.
    let blocks: String
    /// The function that gives a statement the value of a row.
    let function: String
    /// Whether the values are text, which a statement gets back as text.
    let isText: Bool

    /// The text of the passages.
    static let passageText = BlockedColumn(recent: "passageText", value: "text", blocks: "passageTextBlock", function: "passageText", isText: true)
    /// The layouts of the readings of recognized text.
    static let readingLayout = BlockedColumn(recent: "readingLayout", value: "layout", blocks: "readingLayoutBlock", function: "readingLayout", isText: false)

    /// The value of a row, in SQL; no value for a row that has none.
    /// - Parameter row: The identifier of the row, as the statement names it.
    func value(of row: String) -> String { "\(function)(\(row))" }
}
