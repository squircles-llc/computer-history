import AppKit

/// A rounded area filled with a system colour, which follows the appearance: the plate of a
/// group of rows, and the mark on a row that search found.
final class SettingsFillView: NSView {
    private let fill: NSColor
    /// Counts the flashes, so that the end of one does not end a later one.
    private var flashCount = 0

    init(fill: NSColor, cornerRadius: CGFloat = 0) {
        self.fill = fill
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        // What stands on a plate ends at its corners.
        layer?.masksToBounds = cornerRadius > 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }

    // AppKit calls this under the view's appearance, so the colour is the one for it.
    override func updateLayer() {
        layer?.backgroundColor = fill.cgColor
    }

    /// Shows the fill for a moment and takes it away again, for a view that is otherwise
    /// clear. With Reduce Motion the fill comes and goes without a fade.
    func flash() {
        flashCount += 1
        let count = flashCount
        let fades = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func set(_ alpha: CGFloat, over duration: TimeInterval) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = fades ? duration : 0
                animator().alphaValue = alpha
            }
        }
        set(1, over: 0.15)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, flashCount == count else { return }
            set(0, over: 0.6)
        }
    }
}
