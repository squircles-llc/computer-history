import AppKit

/// Says what a model adds and whether it is on this Mac, and offers to download, cancel,
/// resume or delete it. Shown in the search panel's popover and in Settings.
final class ModelStatusView: NSView {
    /// The words for one model.
    struct Wording {
        /// The model as it is named inside a sentence: "search model".
        let name: String
        /// What the app does without the model and what downloading it adds. `%@` stands for the size.
        let offer: String
        /// What the app does with the model.
        let installed: String
        let deleteTitle: String

        static let search = Wording(
            name: "search model",
            offer: "Search finds the words you type. To also find text with a similar meaning, download the search model (%@).",
            installed: "Search finds the words you type and text with a similar meaning.",
            deleteTitle: "Delete Search Model"
        )
        static let pictures = Wording(
            name: "picture model",
            offer: "To also find pictures by what they show, download the picture model (%@).",
            installed: "Search finds pictures by what they show.",
            deleteTitle: "Delete Picture Model"
        )
        static let ranking = Wording(
            name: "ranking model",
            offer: "To show the results that best answer your search first, download the ranking model (%@).",
            installed: "Search shows the results that best answer it first.",
            deleteTitle: "Delete Ranking Model"
        )
        static let transcription = Wording(
            name: "transcription model",
            offer: "To also find what was said in recorded audio, download the transcription model (%@).",
            installed: "Search finds what was said in recorded audio.",
            deleteTitle: "Delete Transcription Model"
        )

        /// What the user is told when a download ended without the model.
        func message(for error: ModelDownloadError) -> String {
            switch error {
            case .insufficientSpace: "There is not enough disk space available to download the \(name)."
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
    /// Lets a download paused for the network's limits go on over it.
    private let resumeButton = NSButton(title: "Resume", target: nil, action: nil)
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
        resumeButton.bezelStyle = .push
        resumeButton.controlSize = .small
        resumeButton.target = self
        resumeButton.action = #selector(resumePressed)
        resumeButton.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [progress, resumeButton, button])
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

    /// The note and the buttons, for a state of the store.
    private func update() {
        let size = ByteCountFormatter.string(fromByteCount: store.package.byteCount, countStyle: .file)
        progress.isHidden = true
        progress.stopAnimation(nil)
        button.isHidden = false
        resumeButton.isHidden = true
        switch store.state {
        case .notDownloaded:
            var text = String(format: wording.offer, size)
            if let error = store.lastError { text = wording.message(for: error) + "\n\n" + text }
            note.stringValue = text
            button.title = "Download"
        case .downloading(let fraction), .waiting(let fraction, _):
            switch store.state {
            case .waiting(_, .constrainedNetwork):
                note.stringValue = "The download is paused while in Low Data Mode to reduce network data usage."
                resumeButton.isHidden = false
            case .waiting(_, .expensiveNetwork):
                note.stringValue = "The download is paused to save cellular data."
                resumeButton.isHidden = false
            case .waiting:
                note.stringValue = "Waiting…"
            default:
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
            button.isHidden = !offersDeletion
        }
        // A row with nothing in it would leave a gap under the note.
        button.superview?.isHidden = progress.isHidden && button.isHidden
    }

    @objc private func resumePressed() {
        store.resume()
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
