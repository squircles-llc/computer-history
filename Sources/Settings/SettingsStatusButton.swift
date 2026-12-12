import AppKit
import SwiftUI

/// The one status item of a row's state, before its buttons: a symbol, or a circle that
/// fills as one thing is fetched. Where the state has a reason (why a download failed or
/// waits), it is a button that shows the reason in a popover; otherwise it only shows.
final class SettingsStatusButton: NSButton {
    static let side: CGFloat = 16

    /// What the circle shows; the hosted view follows it.
    @Observable final class Circle {
        var fraction = 0.0
        var isPaused = false
    }

    private let circle = Circle()
    /// Made when a circle is first shown, as most states have none.
    private var circleView: NSView?
    private func makeCircleView() -> NSView {
        if let circleView { return circleView }
        let view = PassThroughHostingView(rootView: CircleView(circle: circle))
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: centerXAnchor), view.centerYAnchor.constraint(equalTo: centerYAnchor),
            view.widthAnchor.constraint(equalToConstant: Self.side), view.heightAnchor.constraint(equalToConstant: Self.side),
        ])
        circleView = view
        return view
    }
    /// The reason a click shows, if any.
    private(set) var reason: SettingsPage.Reason?
    /// Shows the popover; a test replaces it, as a unit test shows nothing.
    var present: (NSPopover, NSView) -> Void = { popover, view in
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
    }
    /// The popover shown now, for tests.
    private(set) weak var popover: NSPopover?

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        // A status without a reason is disabled, as it takes no click, but keeps its colours.
        (cell as? NSButtonCell)?.imageDimsWhenDisabled = false
        translatesAutoresizingMaskIntoConstraints = false
        target = self
        action = #selector(showReason)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: Self.side), heightAnchor.constraint(equalToConstant: Self.side)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows a symbol in a colour, or in its own colours (its multicolour rendering) where
    /// none is given.
    func show(symbol name: String, color: NSColor?, reason: SettingsPage.Reason?) {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: Self.side - 2, weight: .regular).applying(color == nil ? .preferringMulticolor() : .init()))
        self.image = image
        contentTintColor = color
        circleView?.isHidden = true
        set(reason: reason, value: nil)
    }

    /// Shows how much of one thing is fetched, as the system's determinate circle; a paused
    /// fetch keeps its circle, frozen and grey, where a downloading one is in the accent.
    func show(fraction: Double, isPaused: Bool, reason: SettingsPage.Reason?) {
        image = nil
        circle.fraction = fraction
        circle.isPaused = isPaused
        makeCircleView().isHidden = false
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        set(reason: reason, value: percent)
    }

    /// Shows nothing: the state has no status.
    func clear() {
        image = nil
        circleView?.isHidden = true
        set(reason: nil, value: nil)
    }

    /// Whether a symbol or a circle is shown.
    var isShowing: Bool { image != nil || circleView?.isHidden == false }

    private func set(reason: SettingsPage.Reason?, value: String?) {
        self.reason = reason
        // Only a status with a reason takes clicks and the keyboard's focus.
        isEnabled = reason != nil
        refusesFirstResponder = reason == nil
        toolTip = reason?.label
        setAccessibilityElement(reason != nil || value != nil)
        setAccessibilityLabel(reason?.label)
        setAccessibilityValue(value)
        if reason == nil { popover?.close() }
    }

    @objc private func showReason() {
        guard let reason else { return }
        let label = NSTextField(wrappingLabelWithString: reason.text)
        label.preferredMaxLayoutWidth = 240
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14), label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 12), label.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        let controller = NSViewController()
        controller.view = content
        // A popover takes its size from its controller; a wrapping label gives none by itself.
        content.layoutSubtreeIfNeeded()
        controller.preferredContentSize = content.fittingSize
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        self.popover = popover
        present(popover, self)
    }

    /// The system's determinate circle at the size of a small control. The small size draws a
    /// ring as thick as its hole is wide; the regular size at half its scale is the thin ring
    /// of a download, with the regular size's own proportions. A paused download keeps the
    /// circle without the accent's colour.
    private struct CircleView: View {
        let circle: Circle
        var body: some View {
            ProgressView(value: circle.fraction)
                .progressViewStyle(.circular)
                .controlSize(.regular)
                .scaleEffect(0.5)
                .frame(width: SettingsStatusButton.side, height: SettingsStatusButton.side)
                .saturation(circle.isPaused ? 0 : 1)
                .accessibilityHidden(true)
        }
    }

    /// Leaves clicks to the button around it.
    private final class PassThroughHostingView<Content: View>: NSHostingView<Content> {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
