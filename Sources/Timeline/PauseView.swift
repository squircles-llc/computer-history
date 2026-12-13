import AppKit
import CoreImage

/// What is shown where there is no frame to show: in a pause in recording, at a frame that
/// cannot be read, and when the timeline cannot be loaded. For a pause:
/// the frames on either side of the pause, blurred beyond recognition and dimmed, one
/// turning into the other as the playhead travels across, with a caption that says how
/// long recording was paused.
///
/// The picture changes with every movement of the playhead, so that crossing a pause is
/// seen as travel: the frame before fades into the frame after, each drifts in size, and
/// the dimming is deepest in the middle. A longer pause is dimmed more. With Reduce Motion
/// the pictures keep their size: only their blend and the dimming change.
final class PauseView: NSView {
    private let beforeLayer = CALayer()
    private let afterLayer = CALayer()
    private let dimmingLayer = CALayer()
    /// Holds the layers, under the caption.
    private let pictureView = NSView()
    private var theater: Theater?
    private let titleLabel = NSTextField(labelWithString: PauseView.noRecordingTitle)
    /// What is said of a stretch of the timeline where nothing was recorded.
    static var noRecordingTitle: String { String(localized: "No Recording", comment: "Over a stretch of the timeline where nothing was recorded.") }
    private let durationLabel = NSTextField(labelWithString: "")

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
        let caption = NSStackView(views: [titleLabel, durationLabel])
        caption.orientation = .vertical
        caption.alignment = .centerX
        caption.spacing = 4
        caption.translatesAutoresizingMaskIntoConstraints = false
        addSubview(caption)
        NSLayoutConstraint.activate([
            caption.centerXAnchor.constraint(equalTo: centerXAnchor),
            caption.centerYAnchor.constraint(equalTo: pictureView.centerYAnchor),
        ])
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Scenery: presses and scrolls belong to what lies around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Sets the pause shown.
    /// - Parameters:
    ///   - before: The blurred frame from before the pause (see `blurred(_:)`).
    ///   - after: The blurred frame from after it.
    ///   - duration: How long recording was paused.
    func show(before: CGImage?, after: CGImage?, duration: TimeInterval) {
        beforeLayer.contents = before
        afterLayer.contents = after
        updateDuration(duration)
    }

    /// A pause still in progress grows without changing the pictures behind it.
    func updateDuration(_ duration: TimeInterval) {
        durationLabel.stringValue = Duration.seconds(max(duration.rounded(), 60))
            .formatted(.units(allowed: [.days, .hours, .minutes], width: .wide, maximumUnitCount: 2))
        // From four minutes, the shortest pause, to a day and longer.
        let length = log(max(duration, 240) / 240) / log(86400 / 240)
        deepestDimming = 0.45 + 0.2 * CGFloat(min(length, 1))
        update()
    }

    /// Sets a notice about something that cannot be shown, over the blurred pictures of
    /// what lies on either side of it, blended evenly.
    func show(title: String, detail: String = "", before: CGImage?, after: CGImage?) {
        titleLabel.stringValue = title
        durationLabel.stringValue = detail
        durationLabel.isHidden = detail.isEmpty
        beforeLayer.contents = before
        afterLayer.contents = after
        deepestDimming = 0.5
        progress = 0.5
    }

    /// Pauses and notices keep their blurred pictures inside the same screen.
    /// No light from the last readable frame belongs under a missing recording.
    func configureTheater(enabled: Bool, controlsInset: CGFloat, animated: Bool) {
        let old = pictureRect
        theater = enabled ? Theater(controlsInset: controlsInset) : nil
        layer?.backgroundColor = enabled ? NSColor.black.cgColor : nil
        needsLayout = true
        if animated {
            Theater.transition(on: self, from: old, to: pictureRect)
        } else {
            layer?.removeAnimation(forKey: "theater")
        }
    }

    private var pictureRect: CGRect {
        guard let theater, !bounds.isEmpty else { return bounds }
        let available = theater.available(in: bounds)
        let scale = min(available.width / bounds.width, available.height / bounds.height)
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        return CGRect(x: available.midX - size.width / 2, y: available.midY - size.height / 2, width: size.width, height: size.height)
    }

    override func layout() {
        pictureView.frame = pictureRect
        super.layout()
        // Not `frame`, which for a layer that is scaled means its scaled size: the
        // pictures would be laid out smaller by however much they had drifted.
        for sublayer in [beforeLayer, afterLayer, dimmingLayer] {
            sublayer.bounds = pictureView.bounds
            sublayer.position = CGPoint(x: pictureView.bounds.midX, y: pictureView.bounds.midY)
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
