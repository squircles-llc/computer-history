import AppKit

/// Says what a model adds and whether it is on this Mac, and offers to download, cancel
/// or delete it. Shown in the search panel's popover and in Settings.
final class ModelStatusView: NSView {
    /// The words for one model.
    struct Wording {
        /// The model as it is named inside a sentence: "search model".
        let name: String
        /// What the app does without the model and what downloading it adds. `%@` stands for the size.
        let offer: String
        /// The same when no source has the model.
        let withoutSource: String
        /// What the app does with the model.
        let installed: String
        let deleteTitle: String

        static let search = Wording(
            name: "search model",
            offer: "Search finds the words you type. To also find text with a similar meaning, download the search model (%@).",
            withoutSource: "Search finds the words you type. The search model, which also finds text with a similar meaning, is not available to download.",
            installed: "Search finds the words you type and text with a similar meaning.",
            deleteTitle: "Delete Search Model"
        )
        static let pictures = Wording(
            name: "picture model",
            offer: "To also find pictures by what they show, download the picture model (%@).",
            withoutSource: "The picture model, which finds pictures by what they show, is not available to download.",
            installed: "Search finds pictures by what they show.",
            deleteTitle: "Delete Picture Model"
        )
        static let ranking = Wording(
            name: "ranking model",
            offer: "To show the results that best answer your search first, download the ranking model (%@).",
            withoutSource: "The ranking model, which shows the results that best answer your search first, is not available to download.",
            installed: "Search shows the results that best answer it first.",
            deleteTitle: "Delete Ranking Model"
        )
        static let transcription = Wording(
            name: "transcription model",
            offer: "To also find what was said in recorded audio, download the transcription model (%@).",
            withoutSource: "The transcription model, which finds what was said in recorded audio, is not available to download.",
            installed: "Search finds what was said in recorded audio.",
            deleteTitle: "Delete Transcription Model"
        )

        /// What the user is told when a download ended without the model.
        func message(for error: ModelDownloadError) -> String {
            switch error {
            case .insufficientSpace: "There is not enough disk space available to download the \(name)."
            case .unreachable: "The \(name) could not be downloaded. Make sure your network connection is active and try again."
            case .unavailable: "The \(name) could not be downloaded. Please try again later."
            case .damaged: "The \(name) could not be verified. It may be damaged."
            case .failed(let description): "The \(name) could not be downloaded. \(description)"
            }
        }
    }

    private let store: ModelStore
    private let wording: Wording
    private let note = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let button = NSButton(title: "", target: nil, action: nil)
    /// Whether an installed model can be deleted from here.
    private let offersDeletion: Bool

    init(store: ModelStore, wording: Wording, width: CGFloat, offersDeletion: Bool) {
        self.store = store
        self.wording = wording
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
        NotificationCenter.default.addObserver(forName: .modelStateDidChange, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // In a form the label beside this view lines up with the first line of the note.
    override var firstBaselineOffsetFromTop: CGFloat { note.firstBaselineOffsetFromTop }

    /// The note and the button's title, for a state of the store.
    private func update() {
        let size = ByteCountFormatter.string(fromByteCount: store.package.download?.byteCount ?? 0, countStyle: .file)
        progress.isHidden = true
        progress.stopAnimation(nil)
        button.isHidden = false
        switch store.state {
        case .notDownloaded:
            var text = store.canDownload ? String(format: wording.offer, size) : wording.withoutSource
            if let error = store.lastError { text = wording.message(for: error) + "\n\n" + text }
            note.stringValue = text
            button.title = "Download"
            button.isHidden = !store.canDownload
        case .downloading(let fraction), .waiting(let fraction):
            if case .waiting = store.state {
                note.stringValue = "Waiting…"
            } else {
                note.stringValue = "Downloading the \(wording.name) (\(size))…"
            }
            progress.isHidden = false
            progress.isIndeterminate = false
            progress.doubleValue = fraction
            button.title = "Cancel"
        case .installing:
            note.stringValue = "Preparing the \(wording.name)…"
            progress.isHidden = false
            progress.isIndeterminate = true
            progress.startAnimation(nil)
            button.isHidden = true
        case .installed:
            note.stringValue = wording.installed
            button.title = wording.deleteTitle
            // A model that no source has could not be brought back, so it is not offered for deletion.
            button.isHidden = !(offersDeletion && store.canDownload)
        }
        // A row with nothing in it would leave a gap under the note.
        button.superview?.isHidden = progress.isHidden && button.isHidden
    }

    @objc private func buttonPressed() {
        switch store.state {
        case .notDownloaded: store.download()
        case .downloading, .waiting: store.cancelDownload()
        case .installing: break
        case .installed: store.delete()
        }
    }
}
