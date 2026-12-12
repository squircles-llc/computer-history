import AppKit

/// What the overlay says at "Now" while the screen is not being recorded for a reason the user
/// can change, with the one action that changes it: recording paused, or the Screen Recording
/// permission refused. At "Now" the live desktop shows through the overlay whatever is
/// recorded, so the notice is the only sign that nothing of it is kept.
///
/// It stands where the label on the picture stands at a recorded moment, above the time, on
/// regular glass, and takes the light or dark side of what is behind it from its owner.
final class RecordingNotice: NSView {
    /// What keeps the screen from being recorded, one at a time. Capture reads its switch
    /// before it asks for the permission, and the notice says the first that holds in that
    /// order: allowing the permission records nothing while recording is paused, and turning
    /// recording on is what brings up the system's own request for the permission when it was
    /// never asked.
    enum Reason: Equatable {
        case paused
        case notAllowed

        init?(isRecordingEnabled: Bool, state: CaptureController.State) {
            if !isRecordingEnabled {
                self = .paused
            } else if state == .needsPermission {
                self = .notAllowed
            } else {
                return nil
            }
        }
    }

    /// Called with the reason shown when the user presses the action.
    var onAction: ((Reason) -> Void)?
    private(set) var reason: Reason?

    private let glass = NSGlassEffectView()
    private let titleLabel = NSTextField(labelWithString: "")
    private lazy var actionButton = NSButton(title: "", target: self, action: #selector(act))

    private enum Metrics {
        static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        static let spacing: CGFloat = 10
        static let leadingInset: CGFloat = 14
        static let trailingInset: CGFloat = 5
        static let verticalInset: CGFloat = 5
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.font = Metrics.font
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        // The line is as wide as its words; only a screen too narrow for them cuts them short.
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        actionButton.bezelStyle = .push
        actionButton.borderShape = .capsule
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let line = NSStackView(views: [titleLabel, actionButton])
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = Metrics.spacing
        line.translatesAutoresizingMaskIntoConstraints = false
        // The glass's content view holds a wrapper, which the line is placed in.
        let content = NSView()
        content.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Metrics.leadingInset),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Metrics.trailingInset),
            line.topAnchor.constraint(equalTo: content.topAnchor, constant: Metrics.verticalInset),
            line.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Metrics.verticalInset),
        ])
        glass.contentView = content
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        // A capsule, as the controls beside it are.
        glass.cornerRadius = bounds.height / 2
    }

    /// Says why the screen is not being recorded, with its action, or hides the notice.
    func show(_ reason: Reason?) {
        self.reason = reason
        isHidden = reason == nil
        guard let reason else { return }
        switch reason {
        case .paused:
            titleLabel.stringValue = StatusItemController.statusLine(isRecordingEnabled: false, state: .paused)
            actionButton.title = String(localized: "Resume Recording", comment: "A command that starts recording again after a pause.")
        case .notAllowed:
            titleLabel.stringValue = Permission.screenRecording.consequence
            actionButton.title = Permission.screenRecording.allowTitle
        }
    }

    @objc private func act() {
        reason.map { onAction?($0) }
    }
}
