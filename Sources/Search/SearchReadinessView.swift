import AppKit

/// Says in Settings whether everything recorded can be searched yet (`SearchReadiness`):
/// a line, a bar while recordings are being prepared, what is being prepared, about how
/// long it takes, and what search leaves out until a model is installed.
final class SearchReadinessView: NSStackView, SettingsRowContent {
    private let headline = NSTextField(wrappingLabelWithString: "")
    private let bar = NSProgressIndicator()
    private let work = NSTextField(wrappingLabelWithString: "")
    private let time = NSTextField(labelWithString: "")
    private let download = NSTextField(wrappingLabelWithString: "")
    private var estimate = SearchReadinessEstimate()

    /// What the view says now, for tests.
    private(set) var readiness: SearchReadiness?
    /// Reads the indexes; asked again and again while the view's pane is shown.
    var read: (() async -> IndexingProgress?)?
    private var reading: Task<Void, Never>?
    /// How often the counts are read again while the pane is shown.
    private static let refreshInterval: Duration = .seconds(2)

    init(width: CGFloat) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.widthAnchor.constraint(equalToConstant: 240).isActive = true
        for label in [work, time, download] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
        }
        for label in [headline, work, download] { label.preferredMaxLayoutWidth = width }
        headline.stringValue = String(localized: "Checking…", comment: "In Settings, while the app counts what is still to be prepared for search.")
        for view in [headline, bar, work, time, download] { addArrangedSubview(view) }
        setCustomSpacing(10, after: time)
        for view in [bar, work, time, download] { view.isHidden = true }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func paneWillAppear() {
        reading?.cancel()
        reading = Task { [weak self] in
            while !Task.isCancelled, let self, let read = self.read {
                if let progress = await read() { show(progress) }
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    func paneDidDisappear() {
        reading?.cancel()
        reading = nil
    }

    /// Shows a reading of the indexes; readings that follow each other give the estimate
    /// of the time left.
    func show(_ progress: IndexingProgress, at date: Date = .now) {
        let (seconds, isEstimating) = estimate.update(progress, at: date)
        show(SearchReadiness(progress, secondsRemaining: seconds, isEstimating: isEstimating))
    }

    func show(_ readiness: SearchReadiness) {
        self.readiness = readiness
        headline.stringValue = readiness.headline
        bar.isHidden = readiness.fraction == nil
        bar.doubleValue = readiness.fraction ?? 1
        work.stringValue = readiness.work.joined(separator: "\n")
        work.isHidden = readiness.work.isEmpty
        time.stringValue = readiness.timeRemaining ?? ""
        time.isHidden = readiness.timeRemaining == nil
        download.stringValue = readiness.needsDownload ?? ""
        download.isHidden = readiness.needsDownload == nil
    }
}
