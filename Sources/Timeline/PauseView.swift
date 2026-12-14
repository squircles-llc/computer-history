import AppKit
import CoreImage

/// What is shown where there is no frame to show: in a pause in recording, at a frame that
/// cannot be read, and when the timeline cannot be loaded. For a pause:
/// the frames on either side of the pause, blurred beyond recognition and dimmed, one
/// turning into the other as the playhead travels across, with a caption that says how
/// long recording was paused, between a button that goes to the last picture before the
/// break and one that goes to the first picture after it.
///
/// The picture changes with every movement of the playhead, so that crossing a pause is
/// seen as travel: the frame before fades into the frame after, each drifts in size, and
/// the dimming is deepest in the middle. A longer pause is dimmed more. With Reduce Motion
/// the pictures keep their size: only their blend and the dimming change.
final class PauseView: NSView {
    private var before: CGImage? { didSet { beforeLayer.contents = before } }
    private var after: CGImage? { didSet { afterLayer.contents = after } }
    private let beforeLayer = CALayer()
    private let afterLayer = CALayer()
    private let dimmingLayer = CALayer()
    /// The screen of the pause: the pictures with the caption over them. Its own space is
    /// always the size of the whole view, so in Cinema Mode, where it is shown smaller,
    /// everything on it is smaller by the same amount, as a recorded picture is.
    private let pictureView = NSView()
    private let caption = NSStackView()
    private let theater = Theater()
    private let titleLabel = NSTextField(labelWithString: PauseView.noScreenRecordingTitle)
    static var noScreenRecordingTitle: String {
        String(localized: "No Screen Recording", comment: "Over a break in screen recording, whether or not another source was recorded.")
    }
    private var captionSeconds: TimeInterval?
    private let durationLabel = NSTextField(labelWithString: "")

    /// A way out of the break, to the nearest picture on one side of it.
    enum Direction {
        case backward, forward
    }

    // Beside the caption as the buttons that step a day stand beside the date in Calendar:
    // the one that goes back at its left, the one that goes forward at its right.
    private let previousButton = PauseView.stepButton(.backward)
    private let nextButton = PauseView.stepButton(.forward)
    /// Called when one of the buttons beside the caption is pressed.
    var onJump: ((Direction) -> Void)?
    /// The space between the caption and a button beside it.
    private static let stepSpacing: CGFloat = 24

    /// The dimming in the middle of the pause, from its length.
    private var deepestDimming: CGFloat = 0.5
    /// How much larger a picture is at the far end of its drift.
    private static let drift: CGFloat = 0.12

    /// How far the playhead is across the pause, from 0 at its start to 1 at its end.
    var progress: Double = 0 { didSet { update() } }

    /// Whether the pictures drift in size, or with Reduce Motion stay still.
    private let motion: Motion

    /// - Parameter motion: Whether the pictures drift in size, or with Reduce Motion stay still.
    init(frame frameRect: NSRect = .zero, motion: Motion) {
        self.motion = motion
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        pictureView.wantsLayer = true
        pictureView.frame = bounds
        pictureView.layer?.masksToBounds = true
        // A library containing only sound or activity has no pictures to blur.
        pictureView.layer?.backgroundColor = NSColor.black.cgColor
        addSubview(pictureView)
        // The pictures are dark whatever was on the screen.
        appearance = NSAppearance(named: .darkAqua)
        for sublayer in [beforeLayer, afterLayer, dimmingLayer] {
            sublayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull(), "transform": NSNull()]
            pictureView.layer?.addSublayer(sublayer)
        }
        for picture in [beforeLayer, afterLayer] {
            picture.contentsGravity = .resize
            picture.magnificationFilter = .linear
        }
        dimmingLayer.backgroundColor = NSColor.black.cgColor
        titleLabel.font = .systemFont(ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize, weight: .bold)
        titleLabel.textColor = .labelColor
        durationLabel.font = .preferredFont(forTextStyle: .body)
        durationLabel.textColor = .secondaryLabelColor
        caption.setViews([titleLabel, durationLabel], in: .center)
        caption.orientation = .vertical
        caption.alignment = .centerX
        caption.spacing = 4
        pictureView.addSubview(caption)
        for button in [previousButton, nextButton] {
            button.target = self
            pictureView.addSubview(button)
        }
        placeCaption()
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func stepButton(_ direction: Direction) -> NSButton {
        let back = direction == .backward
        let label = back
            ? String(localized: "Previous Screen Recording", comment: "Help tag and VoiceOver label of the button at the left of “No Screen Recording”. Goes to the last recorded picture before this moment.")
            : String(localized: "Next Screen Recording", comment: "Help tag and VoiceOver label of the button at the right of “No Screen Recording”. Goes to the first recorded picture after this moment.")
        // Recorded time runs from left to right in every language, so these do not mirror.
        let symbol = NSImage(systemSymbolName: back ? "backward.end.fill" : "forward.end.fill", accessibilityDescription: nil)
        let button = NSButton.glass(symbol: symbol, label: label, shape: .circle, target: nil, action: #selector(jump))
        // As large as the controls under the screen, which are the timeline's others.
        button.controlSize = .extraLarge
        // Placed by its frame beside the caption, which is too, so it is made square
        // there and not by the constraint a glass button with only a symbol comes with.
        button.removeConstraints(button.constraints)
        button.translatesAutoresizingMaskIntoConstraints = true
        button.isHidden = true
        return button
    }

    @objc private func jump(_ sender: NSButton) {
        onJump?(sender === previousButton ? .backward : .forward)
    }

    /// Shows a button for each side of the break that has a picture to go to. A sound, a
    /// marker or a recorded window is not a destination.
    func showJumps(previous: Bool, next: Bool) {
        previousButton.isHidden = !previous
        nextButton.isHidden = !next
        needsLayout = true
    }

    // Scenery, but for its buttons: every other press and scroll belongs to what lies around it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return [previousButton, nextButton].first { !$0.isHidden && (hit === $0 || hit.isDescendant(of: $0)) }
    }

    /// Sets the pause shown.
    /// - Parameters:
    ///   - before: The blurred frame from before the pause (see `blurred(_:)`).
    ///   - after: The blurred frame from after it.
    ///   - duration: How long recording was paused.
    func show(before: CGImage?, after: CGImage?, duration: TimeInterval) {
        self.before = before
        self.after = after
        updateDuration(duration)
    }

    /// A pause still in progress grows without changing the pictures behind it.
    func updateDuration(_ duration: TimeInterval) {
        // From four minutes, the shortest pause, to a day and longer.
        let length = log(max(duration, 240) / 240) / log(86400 / 240)
        deepestDimming = 0.45 + 0.2 * CGFloat(min(length, 1))
        update()
        // A marker or a sound can divide navigation without dividing the screen break.
        let seconds = duration.rounded()
        guard seconds != captionSeconds else { return }
        if captionSeconds == nil { titleLabel.stringValue = Self.noScreenRecordingTitle }
        captionSeconds = seconds
        durationLabel.isHidden = seconds < 1
        let elapsed = Duration.seconds(seconds)
        durationLabel.stringValue = seconds < 60
            ? elapsed.formatted(.units(allowed: [.seconds], width: .wide))
            : elapsed.formatted(.units(allowed: [.days, .hours, .minutes], width: .wide, maximumUnitCount: 2))
        placeCaption()
    }

    /// Sets a notice about something that cannot be shown, over the blurred pictures of
    /// what lies on either side of it, blended evenly.
    func show(title: String, detail: String = "", before: CGImage?, after: CGImage?) {
        captionSeconds = nil
        titleLabel.stringValue = title
        durationLabel.stringValue = detail
        durationLabel.isHidden = detail.isEmpty
        placeCaption()
        self.before = before
        self.after = after
        deepestDimming = 0.5
        progress = 0.5
    }

    /// Only the blurred pictures of a pause or notice light the room.
    func configureTheater(enabled: Bool, controlsInset: CGFloat, animated: Bool) {
        theater.configure(on: self, enabled: enabled, controlsInset: controlsInset,
                          animated: animated, screen: { pictureRect })
        update()
    }

    private var pictureRect: CGRect {
        guard theater.isEnabled, !bounds.isEmpty else { return bounds }
        let available = theater.available(in: bounds)
        let scale = min(available.width / bounds.width, available.height / bounds.height)
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        return CGRect(x: available.midX - size.width / 2, y: available.midY - size.height / 2, width: size.width, height: size.height)
    }

    override func layout() {
        pictureView.frame = pictureRect
        pictureView.bounds = CGRect(origin: .zero, size: bounds.size)
        placeCaption()
        super.layout()
        theater.light?.layout(screen: pictureView.frame, bounds: bounds)
        // Not `frame`, which for a layer that is scaled means its scaled size: the
        // pictures would be laid out smaller by however much they had drifted.
        for sublayer in [beforeLayer, afterLayer, dimmingLayer] {
            sublayer.bounds = pictureView.bounds
            sublayer.position = CGPoint(x: pictureView.bounds.midX, y: pictureView.bounds.midY)
        }
    }

    /// Gives the caption the size of its lines, in the middle of the screen, and puts the
    /// two buttons at its sides. Its frame is what its stack is laid out in, so it is set
    /// as soon as the lines change: a frame too low for them, as the empty one of a new
    /// stack is, cannot be satisfied.
    private func placeCaption() {
        // A stack takes a line shown or hidden into its constraints only when they are updated.
        caption.updateConstraintsForSubtreeIfNeeded()
        let size = caption.fittingSize
        caption.frame = backingAlignedRect(
            CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height),
            options: .alignAllEdgesNearest)
        for (button, isBefore) in [(previousButton, true), (nextButton, false)] {
            let side = button.fittingSize.height
            let x = isBefore ? caption.frame.minX - Self.stepSpacing - side : caption.frame.maxX + Self.stepSpacing
            button.frame = backingAlignedRect(
                CGRect(x: x, y: caption.frame.midY - side / 2, width: side, height: side),
                options: .alignAllEdgesNearest)
        }
    }

    private func update() {
        let progress = CGFloat(min(max(self.progress, 0), 1))
        // Even in pace at both ends, where the pictures meet the frames they come from.
        let eased = progress * progress * (3 - 2 * progress)
        afterLayer.opacity = Float(eased)
        // Each picture is its own size at its own end of the pause.
        let drift = motion.reducesMotion() ? 0 : Self.drift
        let beforeScale = 1 + drift * progress, afterScale = 1 + drift * (1 - progress)
        beforeLayer.transform = CATransform3DMakeScale(beforeScale, beforeScale, 1)
        afterLayer.transform = CATransform3DMakeScale(afterScale, afterScale, 1)
        dimmingLayer.opacity = Float(deepestDimming * (0.7 + 0.3 * sin(.pi * progress)))
        theater.light?.show(before, blending: .init(after: after, beforeScale: beforeScale, afterScale: afterScale,
                                                    mix: afterLayer.opacity, dimming: dimmingLayer.opacity))
    }

    private nonisolated static let context = CIContext()

    /// A small, heavily blurred copy of a frame, to be drawn at the frame's size.
    nonisolated static func blurred(_ image: CGImage) -> CGImage? {
        // Blurring a small copy and enlarging it costs little and looks the same.
        let width: CGFloat = 480
        let scale = width / CGFloat(image.width)
        let small = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 28).cropped(to: small.extent)
        return context.createCGImage(blurred, from: small.extent)
    }
}
