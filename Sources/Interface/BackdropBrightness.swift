import AppKit

/// The brightness of what is really under a layer on screen, a picture in the same
/// window and the windows and desktop behind the window alike, as the window server
/// measures it. Nothing is captured or read by the app.
///
/// The layer is a private backdrop layer that tracks the brightness (`tracksLuma`) and
/// tells its delegate when it changes. Two things are not as one would expect (see
/// "A backdrop layer can report the brightness under it" in `Lessons.md`): the window
/// server measures only when the layer is drawn again, so `measure()` is called for as
/// long as the brightness matters, and a hidden or transparent layer reports nothing.
@MainActor final class BackdropBrightness {
    /// The time between two measurements: short enough that what follows the brightness
    /// turns with the picture.
    static let interval = 0.1

    private let layer: CALayer
    private let receiver = Receiver()

    /// - Parameters:
    ///   - layer: A backdrop layer, such as `makeLayer()` gives.
    ///   - onChange: Called with the brightness, from 0 to 1, when it has changed.
    init(layer: CALayer, onChange: @escaping @MainActor (Double) -> Void) {
        self.layer = layer
        receiver.onBrightness = onChange
        layer.delegate = receiver
        layer.setValue(Self.interval, forKey: "lumaUpdateRate")
        layer.setValue(true, forKey: "tracksLuma")
    }

    /// Whether the brightness is measured at all. The window server reports in time for
    /// about five layers of a window and seldom for more, so one that is not needed is
    /// switched off.
    var isTracking = true {
        didSet {
            guard isTracking != oldValue else { return }
            layer.setValue(isTracking, forKey: "tracksLuma")
        }
    }

    /// Has the window server measure again.
    func measure() {
        guard isTracking else { return }
        layer.setNeedsDisplay()
    }

    /// A layer that shows what is behind it unchanged, and so shows nothing of its own;
    /// `nil` where the system has no such layer.
    static func makeLayer() -> CALayer? {
        guard let layerClass = NSClassFromString("CABackdropLayer") as? CALayer.Type else { return nil }
        let layer = layerClass.init()
        layer.setValue(true, forKey: "windowServerAware")
        // At a lower scale the layer would show a soft copy of what is behind it.
        layer.setValue(1.0, forKey: "scale")
        return layer
    }

    /// The layer calls its delegate; the method is found by name.
    private final class Receiver: NSObject, CALayerDelegate {
        var onBrightness: (@MainActor (Double) -> Void)?

        @objc(backdropLayer:didChangeLuma:) func backdropLayer(_ layer: CALayer, didChangeLuma luma: Double) {
            if Thread.isMainThread {
                MainActor.assumeIsolated { onBrightness?(luma) }
            } else {
                DispatchQueue.main.async { self.onBrightness?(luma) }
            }
        }
    }
}

/// An invisible view, laid under something that floats over a picture, that says
/// whether what is under it is light or dark.
final class BackdropToneView: NSView {
    private(set) var tone = BackdropTone()
    private var brightness: BackdropBrightness?
    private let backdrop = BackdropBrightness.makeLayer()
    /// Called when the view has changed between light and dark.
    var onToneChange: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer = CALayer()
        wantsLayer = true
        guard let backdrop else { return }
        layer?.addSublayer(backdrop)
        brightness = BackdropBrightness(layer: backdrop) { [weak self] in self?.adapt(toBrightness: $0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Changes sides if the brightness, from 0 to 1, is clearly the other one.
    func adapt(toBrightness brightness: Double) {
        let wasLight = tone.isLight
        tone.adapt(toBrightness: brightness)
        if tone.isLight != wasLight { onToneChange?() }
    }

    /// Has the window server measure again, or, with `false`, stops the measuring: for
    /// when nothing shows above the view.
    func measure(_ isNeeded: Bool = true) {
        brightness?.isTracking = isNeeded
        brightness?.measure()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop?.frame = bounds
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
