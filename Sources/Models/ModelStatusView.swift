import AppKit

/// Says what a model adds and whether it is on this Mac, and offers to download it, or to
/// cancel or resume its download. Shown in the search panel's popover. Its words are also
/// those of the model's row in Settings.
final class ModelStatusView: NSView {
    /// The words for one model, each a whole sentence so that each language words it whole.
    enum Wording {
        case search, pictures, ranking, transcription

        /// What the app does without the model and what downloading it adds, with the size of the download.
        func offer(size: String) -> String {
            switch self {
            case .search: String(localized: "Search finds the words you type. To also find text with a similar meaning, download the search model (\(size)).", comment: "Offers the search model. The placeholder is the size of the download, such as 1.2 GB.")
            case .pictures: String(localized: "To also find pictures by what they show, download the picture model (\(size)).", comment: "Offers the picture model. The placeholder is the size of the download, such as 1.2 GB.")
            case .ranking: String(localized: "To show the results that best answer your search first, download the ranking model (\(size)).", comment: "Offers the ranking model. The placeholder is the size of the download, such as 1.2 GB.")
            case .transcription: String(localized: "To also find what was said in recorded audio, download the transcription model (\(size)).", comment: "Offers the transcription model. The placeholder is the size of the download, such as 1.2 GB.")
            }
        }

        /// What the app does with the model.
        var installed: String {
            switch self {
            case .search: String(localized: "Search finds the words you type and text with a similar meaning.", comment: "Says what the search model does, once it is installed.")
            case .pictures: String(localized: "Search finds pictures by what they show.", comment: "Says what the picture model does, once it is installed.")
            case .ranking: String(localized: "Search shows the results that best answer it first.", comment: "Says what the ranking model does, once it is installed.")
            case .transcription: String(localized: "Search finds what was said in recorded audio.", comment: "Says what the transcription model does, once it is installed.")
            }
        }

        /// What the model adds to search, in Settings, whatever its state: the row's value
        /// says whether it is on this Mac and its size.
        var purpose: String {
            switch self {
            case .search: String(localized: "Finds text with a similar meaning to your search.", comment: "In Settings, Search: what the search model adds to search, under its name.")
            case .pictures: String(localized: "Finds pictures by what they show.", comment: "In Settings, Search: what the picture model adds to search, under its name.")
            case .ranking: String(localized: "Shows the results that best answer your search first.", comment: "In Settings, Search: what the ranking model adds to search, under its name.")
            case .transcription: String(localized: "Finds what was said in recorded audio.", comment: "In Settings, Search: what the transcription model adds to search, under its name.")
            }
        }

        /// What the alert asks before the model is deleted.
        var deleteQuestion: String {
            switch self {
            case .search: String(localized: "Are you sure you want to delete the search model?", comment: "In Settings, Search: an alert shown before the downloaded search model is deleted.")
            case .pictures: String(localized: "Are you sure you want to delete the picture model?", comment: "In Settings, Search: an alert shown before the downloaded picture model is deleted.")
            case .ranking: String(localized: "Are you sure you want to delete the ranking model?", comment: "In Settings, Search: an alert shown before the downloaded ranking model is deleted.")
            case .transcription: String(localized: "Are you sure you want to delete the transcription model?", comment: "In Settings, Search: an alert shown before the downloaded transcription model is deleted.")
            }
        }

        /// The button of that alert that deletes the model.
        var deleteTitle: String {
            switch self {
            case .search: String(localized: "Delete Search Model", comment: "The button of an alert that deletes the downloaded search model.")
            case .pictures: String(localized: "Delete Picture Model", comment: "The button of an alert that deletes the downloaded picture model.")
            case .ranking: String(localized: "Delete Ranking Model", comment: "The button of an alert that deletes the downloaded ranking model.")
            case .transcription: String(localized: "Delete Transcription Model", comment: "The button of an alert that deletes the downloaded transcription model.")
            }
        }

        /// While the model downloads, with the size of the download.
        func downloading(size: String) -> String {
            switch self {
            case .search: String(localized: "Downloading the search model (\(size))…", comment: "While the search model downloads. The placeholder is the size of the download.")
            case .pictures: String(localized: "Downloading the picture model (\(size))…", comment: "While the picture model downloads. The placeholder is the size of the download.")
            case .ranking: String(localized: "Downloading the ranking model (\(size))…", comment: "While the ranking model downloads. The placeholder is the size of the download.")
            case .transcription: String(localized: "Downloading the transcription model (\(size))…", comment: "While the transcription model downloads. The placeholder is the size of the download.")
            }
        }

        /// While the downloaded model is made ready.
        var preparing: String {
            switch self {
            case .search: String(localized: "Preparing the search model…", comment: "While the downloaded search model is made ready.")
            case .pictures: String(localized: "Preparing the picture model…", comment: "While the downloaded picture model is made ready.")
            case .ranking: String(localized: "Preparing the ranking model…", comment: "While the downloaded ranking model is made ready.")
            case .transcription: String(localized: "Preparing the transcription model…", comment: "While the downloaded transcription model is made ready.")
            }
        }

        /// What the user is told when a download ended without the model.
        func message(for error: ModelDownloadError) -> String {
            switch error {
            case .insufficientSpace:
                switch self {
                case .search: String(localized: "There is not enough disk space available to download the search model.", comment: "When the search model could not be downloaded.")
                case .pictures: String(localized: "There is not enough disk space available to download the picture model.", comment: "When the picture model could not be downloaded.")
                case .ranking: String(localized: "There is not enough disk space available to download the ranking model.", comment: "When the ranking model could not be downloaded.")
                case .transcription: String(localized: "There is not enough disk space available to download the transcription model.", comment: "When the transcription model could not be downloaded.")
                }
            case .unavailable:
                switch self {
                case .search: String(localized: "The search model could not be downloaded. Try again later.", comment: "When the search model could not be downloaded.")
                case .pictures: String(localized: "The picture model could not be downloaded. Try again later.", comment: "When the picture model could not be downloaded.")
                case .ranking: String(localized: "The ranking model could not be downloaded. Try again later.", comment: "When the ranking model could not be downloaded.")
                case .transcription: String(localized: "The transcription model could not be downloaded. Try again later.", comment: "When the transcription model could not be downloaded.")
                }
            case .damaged:
                switch self {
                case .search: String(localized: "The search model could not be verified. It may be damaged.", comment: "When the downloaded search model is not the one expected.")
                case .pictures: String(localized: "The picture model could not be verified. It may be damaged.", comment: "When the downloaded picture model is not the one expected.")
                case .ranking: String(localized: "The ranking model could not be verified. It may be damaged.", comment: "When the downloaded ranking model is not the one expected.")
                case .transcription: String(localized: "The transcription model could not be verified. It may be damaged.", comment: "When the downloaded transcription model is not the one expected.")
                }
            case .failed(let description):
                // The system's description of the failure, in the user's language.
                switch self {
                case .search: String(localized: "The search model could not be downloaded. \(description)", comment: "When the search model could not be downloaded. The placeholder is the system's description of why, a sentence.")
                case .pictures: String(localized: "The picture model could not be downloaded. \(description)", comment: "When the picture model could not be downloaded. The placeholder is the system's description of why, a sentence.")
                case .ranking: String(localized: "The ranking model could not be downloaded. \(description)", comment: "When the ranking model could not be downloaded. The placeholder is the system's description of why, a sentence.")
                case .transcription: String(localized: "The transcription model could not be downloaded. \(description)", comment: "When the transcription model could not be downloaded. The placeholder is the system's description of why, a sentence.")
                }
            }
        }
    }

    private let store: ModelStore
    private let wording: Wording
    private let note = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let button = NSButton(title: "", target: nil, action: nil)
    /// Lets a download paused for the network's limits go on over it.
    private let resumeButton = NSButton(title: ModelStatusView.resumeTitle, target: nil, action: nil)

    /// Why a download ended without the model, in a few words, for a row of Settings that
    /// names the model already.
    static func shortMessage(for error: ModelDownloadError) -> String {
        switch error {
        case .insufficientSpace: String(localized: "There isn’t enough disk space.", comment: "In Settings, Search: in the popover of the warning symbol beside a model, when it could not be downloaded for want of disk space.")
        case .unavailable: String(localized: "The download failed. Try again later.", comment: "In Settings, Search: in the popover of the warning symbol beside a model, when it could not be downloaded.")
        case .damaged: String(localized: "The download was damaged. Try again.", comment: "In Settings, Search: in the popover of the warning symbol beside a model, when the downloaded model is not the one expected.")
        // The system's description of the failure, in the user's language.
        case .failed(let description): description
        }
    }

    /// The words that are the same for every model.
    static var resumeTitle: String { String(localized: "download.resume", defaultValue: "Resume", comment: "A button that goes on with a download paused to save network data.") }
    static var downloadTitle: String { String(localized: "Download", comment: "A button that downloads a model.") }
    static var pausedForLowDataMode: String { String(localized: "The download is paused while in Low Data Mode to reduce network data usage.", comment: "While a download waits because the network is in Low Data Mode. Write Low Data Mode as System Settings, Network, names the switch in your language, in that form.") }
    static var pausedForCellularData: String { String(localized: "The download is paused to save cellular data.", comment: "While a download waits because the network is a cellular one.") }
    static var waiting: String { String(localized: "Waiting…", comment: "While a download waits for the network.") }

    init(store: ModelStore, wording: Wording, width: CGFloat) {
        self.store = store
        self.wording = wording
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

    /// The note and the buttons, for a state of the store.
    private func update() {
        let size = ByteCountFormatter.string(fromByteCount: store.package.byteCount, countStyle: .file)
        progress.isHidden = true
        progress.stopAnimation(nil)
        button.isHidden = false
        resumeButton.isHidden = true
        switch store.state {
        case .notDownloaded:
            var text = wording.offer(size: size)
            if let error = store.lastError { text = String(localized: "\(wording.message(for: error))\n\n\(text)", comment: "Why a download failed, then, as a paragraph of its own, the offer to download again.") }
            note.stringValue = text
            button.title = Self.downloadTitle
        case .downloading(let fraction), .waiting(let fraction, _):
            switch store.state {
            case .waiting(_, .constrainedNetwork):
                note.stringValue = Self.pausedForLowDataMode
                resumeButton.isHidden = false
            case .waiting(_, .expensiveNetwork):
                note.stringValue = Self.pausedForCellularData
                resumeButton.isHidden = false
            case .waiting:
                note.stringValue = Self.waiting
            default:
                note.stringValue = wording.downloading(size: size)
            }
            progress.isHidden = false
            progress.isIndeterminate = false
            progress.doubleValue = fraction
            button.title = SystemString.cancel.text
        case .installing:
            note.stringValue = wording.preparing
            progress.isHidden = false
            progress.isIndeterminate = true
            progress.startAnimation(nil)
            button.isHidden = true
        case .installed:
            note.stringValue = wording.installed
            button.isHidden = true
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
        case .installed: break
        }
    }
}
