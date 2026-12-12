import AppKit

/// A button on the timeline at one edge of a pause in recording, which goes across the
/// pause to its other edge.
///
/// The button that goes back stands at the pause's end, where recording resumed, and the
/// one that goes forward at its start, where recording stopped: each is where the
/// playhead rests next to the pause, and points across it.
final class TimelineGapButton: NSButton {
    enum Direction {
        case backward, forward
    }

    static let size = NSSize(width: 22, height: 22)

    let direction: Direction
    /// The offset the button goes to: the far edge of its pause.
    var destination: TimeInterval = 0
    /// Called with `destination` when the button is pressed.
    var onSkip: ((TimeInterval) -> Void)?

    init(direction: Direction) {
        self.direction = direction
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        let label = direction == .backward
            ? String(localized: "Back to the End of the Previous Recording", comment: "A button over a stretch of the timeline with no recording.")
            : String(localized: "Forward to the Start of the Next Recording", comment: "A button over a stretch of the timeline with no recording.")
        // The timeline's glass is the surface; the button is a plain symbol on it.
        image = NSImage(systemSymbolName: direction == .backward ? "backward.end.fill" : "forward.end.fill", accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        imagePosition = .imageOnly
        isBordered = false
        contentTintColor = .secondaryLabelColor
        toolTip = label
        // On the timeline, which runs left to right in every language, back is always left.
        userInterfaceLayoutDirection = .leftToRight
        // VoiceOver names the button itself, not its symbol.
        setAccessibilityLabel(label)
        target = self
        action = #selector(skip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func skip() { onSkip?(destination) }
}
