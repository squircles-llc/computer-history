import AppKit

/// Says what search can find with and without the search model, and offers to download,
/// cancel or delete it. Shown in the search panel's popover and in Settings.
final class SearchModelView: NSView {
    private let store: EmbeddingModelStore
    private let note = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let button = NSButton(title: "", target: nil, action: nil)
    /// Whether an installed model can be deleted from here.
    private let offersDeletion: Bool

    init(store: EmbeddingModelStore, width: CGFloat, offersDeletion: Bool) {
        self.store = store
        self.offersDeletion = offersDeletion
        super.init(frame: .zero)
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = width
        progress.style = .bar
        progress.controlSize = .small
        progress.minValue = 0
        progress.maxValue = 1
        button.bezelStyle = .push
        button.controlSize = .small
        button.target = self
        button.action = #selector(buttonPressed)
        button.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [progress, button])
        row.spacing = 8
        let stack = NSStackView(views: [note, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(equalToConstant: width),
            progress.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        NotificationCenter.default.addObserver(forName: .embeddingModelStateDidChange, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // In a form the label beside this view lines up with the first line of the note.
    override var firstBaselineOffsetFromTop: CGFloat { note.firstBaselineOffsetFromTop }

    private func update() {
        let size = ByteCountFormatter.string(fromByteCount: store.model.byteCount, countStyle: .file)
        progress.isHidden = true
        progress.stopAnimation(nil)
        button.isHidden = false
        switch store.state {
        case .notDownloaded:
            var text = "Search finds the words you type. To also find text with a similar meaning, download the search model (\(size))."
            if let error = store.lastError { text = "The search model could not be downloaded. \(error.localizedDescription)\n\n" + text }
            note.stringValue = text
            button.title = "Download"
        case .downloading(let fraction):
            note.stringValue = "Downloading the search model (\(size))…"
            progress.isHidden = false
            progress.isIndeterminate = false
            progress.doubleValue = fraction
            button.title = "Cancel"
        case .installing:
            note.stringValue = "Preparing the search model…"
            progress.isHidden = false
            progress.isIndeterminate = true
            progress.startAnimation(nil)
            button.isHidden = true
        case .installed:
            note.stringValue = "Search finds the words you type and text with a similar meaning."
            button.title = "Delete Search Model"
            button.isHidden = !offersDeletion
        }
    }

    @objc private func buttonPressed() {
        switch store.state {
        case .notDownloaded: store.download()
        case .downloading: store.cancelDownload()
        case .installing: break
        case .installed: store.delete()
        }
    }
}
