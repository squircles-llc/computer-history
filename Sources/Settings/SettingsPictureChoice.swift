import AppKit

/// A choice between looks in a row of Settings, as System Settings offers Appearance: each
/// look is shown small, side by side, with its name under it, and the chosen one has a
/// ring. Together the looks fill the row's width.
final class SettingsPictureChoice: NSView {
    /// The space between two looks: what a row leaves at its edges.
    static let gap = SettingsRowView.inset

    private(set) var options: [Option] = []
    private let select: (Int) -> Void

    var selectedIndex: Int? {
        get { options.firstIndex { $0.state == .on } }
        set { for (index, option) in options.enumerated() { option.state = index == newValue ? .on : .off } }
    }

    var isEnabled = true {
        didSet { options.forEach { $0.isEnabled = isEnabled } }
    }

    /// - Parameter id: What comes before each look's own identifier in the identifier of its button.
    init(id: String, title: String, options declared: [SettingsPage.Picture], select: @escaping (Int) -> Void) {
        self.select = select
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(title)
        var constraints: [NSLayoutConstraint] = []
        for (index, declared) in declared.enumerated() {
            let option = Option(declared)
            option.tag = index
            option.target = self
            option.action = #selector(pressed)
            option.setAccessibilityIdentifier(id + "." + declared.id)
            option.translatesAutoresizingMaskIntoConstraints = false
            addSubview(option)
            constraints += [
                option.topAnchor.constraint(equalTo: topAnchor), option.bottomAnchor.constraint(equalTo: bottomAnchor),
                option.leadingAnchor.constraint(equalTo: options.last?.trailingAnchor ?? leadingAnchor, constant: options.isEmpty ? 0 : Self.gap),
            ]
            if let first = options.first { constraints.append(option.widthAnchor.constraint(equalTo: first.widthAnchor)) }
            options.append(option)
        }
        if let last = options.last { constraints.append(last.trailingAnchor.constraint(equalTo: trailingAnchor)) }
        NSLayoutConstraint.activate(constraints)
        setAccessibilityChildren(options)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func pressed(_ sender: Option) {
        // The press turned the look on, or turned the chosen look off, which stays chosen.
        let isNew = sender.state == .on
        selectedIndex = sender.tag
        if isNew { select(sender.tag) }
    }

    /// One look: its picture, scaled as a whole to the width it is given, and its name.
    final class Option: NSButton {
        private static let cornerRadius: CGFloat = 8
        private static let ringWidth: CGFloat = 3

        private let display = NSView()
        private let ring = Ring()
        private let label: NSTextField
        private let pictureSize: NSSize
        /// The frame of the picture, in the button.
        var pictureFrame: NSRect { display.frame }

        init(_ declared: SettingsPage.Picture) {
            let picture = declared.make()
            pictureSize = picture.frame.size
            label = NSTextField(labelWithString: declared.title)
            super.init(frame: .zero)
            setButtonType(.pushOnPushOff)
            isBordered = false
            title = ""
            imagePosition = .noImage
            setAccessibilityLabel(declared.title)

            // The scenery of the choice: it takes no input and is not read by itself.
            let scenery = SettingsPreview(picture)
            scenery.translatesAutoresizingMaskIntoConstraints = true
            scenery.frame = NSRect(origin: .zero, size: pictureSize)
            display.autoresizesSubviews = false
            display.wantsLayer = true
            display.layer?.cornerCurve = .continuous
            display.layer?.masksToBounds = true
            display.addSubview(scenery)
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            for view in [display, ring, label] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            NSLayoutConstraint.activate([
                display.topAnchor.constraint(equalTo: topAnchor), display.leadingAnchor.constraint(equalTo: leadingAnchor),
                display.trailingAnchor.constraint(equalTo: trailingAnchor),
                display.heightAnchor.constraint(equalTo: display.widthAnchor, multiplier: pictureSize.height / pictureSize.width),
                ring.topAnchor.constraint(equalTo: display.topAnchor, constant: -Self.ringWidth),
                ring.bottomAnchor.constraint(equalTo: display.bottomAnchor, constant: Self.ringWidth),
                ring.leadingAnchor.constraint(equalTo: display.leadingAnchor, constant: -Self.ringWidth),
                ring.trailingAnchor.constraint(equalTo: display.trailingAnchor, constant: Self.ringWidth),
                label.topAnchor.constraint(equalTo: display.bottomAnchor, constant: 7),
                label.centerXAnchor.constraint(equalTo: centerXAnchor),
                label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor),
                label.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            show()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

        override var state: NSControl.StateValue { didSet { show() } }
        override var isEnabled: Bool { didSet { show() } }

        private func show() {
            let isOn = state == .on
            ring.isOn = isOn
            label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: isOn ? .semibold : .regular)
            label.textColor = !isEnabled ? .disabledControlTextColor : isOn ? .labelColor : .secondaryLabelColor
            display.alphaValue = isEnabled ? 1 : 0.5
        }

        override func layout() {
            super.layout()
            if display.bounds.size != pictureSize { display.bounds = NSRect(origin: .zero, size: pictureSize) }
            // The corner is rounded in the picture's own points, which the display scales.
            let scale = pictureSize.width / max(1, display.frame.width)
            display.layer?.cornerRadius = Self.cornerRadius * scale
        }

        // The whole look is one button, whatever its picture is made of.
        override func hitTest(_ point: NSPoint) -> NSView? {
            super.hitTest(point) == nil ? nil : self
        }

        override func draw(_ dirtyRect: NSRect) {}

        override var focusRingMaskBounds: NSRect { display.frame }

        override func drawFocusRingMask() {
            NSBezierPath(continuousRect: display.frame, radius: Self.cornerRadius).fill()
        }

        override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }

        override func accessibilityValue() -> Any? { state == .on ? 1 : 0 }

        /// The edge of a look: a ring in the accent color around the chosen one, and a
        /// hairline on the others, which keeps a dark picture apart from a dark plate.
        private final class Ring: NSView {
            var isOn = false { didSet { needsDisplay = true } }

            override func hitTest(_ point: NSPoint) -> NSView? { nil }

            override func viewDidChangeEffectiveAppearance() {
                super.viewDidChangeEffectiveAppearance()
                needsDisplay = true
            }

            override func draw(_ dirtyRect: NSRect) {
                let width = isOn ? Option.ringWidth : 1
                // The ring lies around the picture, the hairline on its last point.
                let inset = isOn ? width / 2 : Option.ringWidth + width / 2
                let radius = Option.cornerRadius + (isOn ? width / 2 : -width / 2)
                let path = NSBezierPath(continuousRect: bounds.insetBy(dx: inset, dy: inset), radius: radius)
                path.lineWidth = width
                (isOn ? NSColor.controlAccentColor : .separatorColor).setStroke()
                path.stroke()
            }
        }
    }
}
