import AppKit

/// Shows how far each index has come: one row each for the text read from frames, the
/// index of words, the vectors that find text by meaning, and the pictures.
final class IndexingStatusView: NSView {
    private struct Row {
        let bar = NSProgressIndicator()
        let detail = NSTextField(labelWithString: "")
    }

    private let rows = (text: Row(), speech: Row(), words: Row(), meaning: Row(), pictures: Row())
    private let firstLabel = NSTextField(labelWithString: "Text in Frames")

    init() {
        super.init(frame: .zero)
        let grid = NSGridView()
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        for (label, row) in [
            (firstLabel, rows.text), (NSTextField(labelWithString: "Speech"), rows.speech), (NSTextField(labelWithString: "Words"), rows.words),
            (NSTextField(labelWithString: "Meaning"), rows.meaning), (NSTextField(labelWithString: "Pictures"), rows.pictures),
        ] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            row.bar.style = .bar
            row.bar.controlSize = .small
            row.bar.isIndeterminate = false
            row.bar.minValue = 0
            row.bar.maxValue = 1
            row.detail.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            row.detail.textColor = .secondaryLabelColor
            grid.addRow(with: [label, row.bar, row.detail])
        }
        grid.column(at: 1).width = 120
        grid.rowAlignment = .none
        for index in 0..<grid.numberOfRows { grid.row(at: index).yPlacement = .center }
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: topAnchor), grid.bottomAnchor.constraint(equalTo: bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: leadingAnchor), grid.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        for row in [rows.text, rows.speech, rows.words, rows.meaning, rows.pictures] { show(.checking, in: row, unit: "") }
    }

    /// Lines the first row up with the label of the form it stands in. The first row is
    /// as tall as its tallest view, and its label is centered in it.
    override var firstBaselineOffsetFromTop: CGFloat {
        let rowHeight = [firstLabel, rows.text.bar, rows.text.detail].map(\.intrinsicContentSize.height).max() ?? 0
        return (rowHeight - firstLabel.intrinsicContentSize.height) / 2 + firstLabel.firstBaselineOffsetFromTop
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ progress: IndexingProgress) {
        show(.counted(progress.text), in: rows.text, unit: "frames")
        show(progress.speech, in: rows.speech, unit: "recordings", model: "transcription model")
        show(.counted(progress.words), in: rows.words, unit: "passages")
        show(progress.meaning, in: rows.meaning, unit: "passages", model: "search model")
        show(progress.pictures, in: rows.pictures, unit: "frames", model: "picture model")
    }

    /// The text of each row, for tests.
    var details: [String] { [rows.text, rows.speech, rows.words, rows.meaning, rows.pictures].map(\.detail.stringValue) }

    private func show(_ stage: IndexingProgress.Stage, in row: Row, unit: String, model: String = "") {
        switch stage {
        case .counted(let count):
            row.bar.isHidden = false
            row.bar.doubleValue = count.fraction
            row.detail.stringValue = "\(min(count.done, count.total).formatted()) of \(count.total.formatted()) \(unit)"
        case .checking:
            row.bar.isHidden = true
            row.detail.stringValue = "Checking…"
        case .needsModel:
            row.bar.isHidden = true
            row.detail.stringValue = "Requires the \(model)"
        }
    }
}
