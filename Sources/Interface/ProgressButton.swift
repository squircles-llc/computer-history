import AppKit

/// A button that shows a spinning progress indicator in place of its image while what it
/// switched on is on its way. It stays a button: a click still reaches its action.
final class ProgressButton: NSButton {
    private let indicator = NSProgressIndicator()
    /// The button's own image, kept while the indicator stands in its place.
    private var replacedImage: NSImage?

    /// Whether what the button switched on is on its way. The indicator shows only while the
    /// button is enabled: a button that cannot be used has nothing on its way.
    var showsProgress = false {
        didSet { if showsProgress != oldValue { update() } }
    }

    /// Whether the indicator stands in place of the image now.
    var isShowingProgress: Bool { replacedImage != nil }

    override var isEnabled: Bool {
        didSet { update() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isIndeterminate = true
        indicator.isDisplayedWhenStopped = false
        // AppKit draws a spinner in the colour of its appearance and gives no other way to
        // tint one: white in the dark appearance, as the image of a button filled with the
        // accent colour is drawn, whatever the appearance of the button.
        indicator.appearance = NSAppearance(named: .darkAqua)
        indicator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(indicator)
        NSLayoutConstraint.activate([
            indicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            indicator.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A press on the indicator is a press on the button.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    private func update() {
        let shows = showsProgress && isEnabled
        guard shows != isShowingProgress else { return }
        if shows, let image {
            replacedImage = image
            // An image that draws nothing, of the same size: the button keeps its size.
            self.image = NSImage(size: image.size, flipped: false) { _ in true }
            indicator.startAnimation(nil)
        } else if let replacedImage {
            image = replacedImage
            self.replacedImage = nil
            indicator.stopAnimation(nil)
        }
        // VoiceOver reads this in place of the button's value while it holds.
        setAccessibilityValueDescription(isShowingProgress ? String(localized: "Loading…", comment: "What VoiceOver says of a button while what it does is being prepared.") : nil)
    }
}
