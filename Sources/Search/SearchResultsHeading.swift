import AppKit

/// The heading of the search results that no model judged to answer the query, as a section
/// header of the results grid: a line across the grid when results stand above it, and the
/// heading's title under it. When no result was judged close, a note above the title says so.
/// VoiceOver reads it as a heading.
final class SearchResultsHeading: NSView, NSCollectionViewElement {
    static let identifier = NSUserInterfaceItemIdentifier("SearchResultsHeading")
    static var title: String { String(localized: "Other Results", comment: "A heading in the search results: the results below it were not judged close to what was searched for.") }

    /// The heading's height: the panel's padding above the title, then the title, and the
    /// note's line when no result was judged close.
    static func height(noneClose: Bool) -> CGFloat { noneClose ? height + noteHeight : height }

    static var noCloseMatches: String {
        String(localized: "No Close Matches", comment: "A note above the search results when no result was judged close to what was searched for; the results under it are the others found.")
    }
    /// The height of a heading with its title alone.
    static let height: CGFloat = 30
    /// The note's line, above the title.
    private static let noteHeight: CGFloat = 20

    private let line = NSBox()
    private let label = NSTextField(labelWithString: SearchResultsHeading.title)
    private let note = NSTextField(labelWithString: SearchResultsHeading.noCloseMatches)

    /// Shows the note, when no result was judged close, or hides it.
    func show(noneClose: Bool) {
        note.isHidden = !noneClose
        setAccessibilityLabel(noneClose ? LocalizedText.names([note.stringValue, Self.title]) : Self.title)
    }

    /// The line separates the results above from those below. At the top of the grid, with
    /// none above, the panel's own line above the results stands for it. The heading reads
    /// where it stands from the layout, which also moves it without asking for it again.
    func apply(_ layoutAttributes: NSCollectionViewLayoutAttributes) {
        line.isHidden = layoutAttributes.frame.minY <= 0 
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        line.boxType = .separator
        line.setAccessibilityElement(false)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityElement(false)
        note.font = .systemFont(ofSize: NSFont.systemFontSize)
        note.textColor = .secondaryLabelColor
        note.setAccessibilityElement(false)
        note.isHidden = true
        for subview in [line, label, note] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: topAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SearchPanelView.padding),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SearchPanelView.padding),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SearchPanelView.padding),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -SearchPanelView.padding),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
            note.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SearchPanelView.padding),
            note.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -SearchPanelView.padding),
            note.topAnchor.constraint(equalTo: topAnchor, constant: SearchPanelView.padding / 2),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.headingRole)
        show(noneClose: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
