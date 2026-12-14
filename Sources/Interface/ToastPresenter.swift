import AppKit

/// Shows a brief confirmation in the middle of a screen, such as "Marker Added" after a
/// marker is added: the screen of the window whose command it confirms, else the one the
/// presenter is given. It appears over whatever is frontmost and never takes focus, and it is
/// a square that grows to hold a longer title, which wraps onto a second line.
///
/// Each toast has a window of its own. A window keeps what it last drew until it is drawn
/// again, and the window server shows a window ordered in before AppKit's next pass draws its
/// new content: a toast shown on an earlier toast's window showed the earlier toast first.
final class ToastPresenter {
    private let motion: Motion
    /// The display a toast is shown on when it confirms nothing shown in a window.
    private let display: () -> DisplayFrame?
    /// Puts a toast's window on screen, without taking focus.
    private let orderIn: (NSWindow) -> Void
    /// The toast on screen and the task that fades it out.
    private var current: (panel: NSPanel, dismissal: Task<Void, Never>)?

    private enum Metrics {
        /// The toast is a square of this side unless its title needs more room.
        static let minimumSide: CGFloat = 132
        /// The widest a toast grows to hold its title, which wraps onto a second line beyond it.
        static let maximumWidth: CGFloat = minimumSide * 2
        static let titleLines = 2
        static let symbolPointSize: CGFloat = 46
        /// The square the symbol is centered in.
        static let symbolBox: CGFloat = 56
        /// Space between the symbol box and the top of the title's capital letters.
        static let spacing: CGFloat = 8
        /// Space between the title and the toast's sides, clear of its rounded corners.
        static let sideMargin: CGFloat = 16
        static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        /// Height of the title's capital letters.
        static let capHeight: CGFloat = font.capHeight
        /// The space above the symbol and below the title's last baseline: what centres a
        /// one-line title's group in the square.
        static let verticalMargin: CGFloat = (minimumSide - (symbolBox + spacing + capHeight)) / 2
    }

    /// A presenter whose toasts fade out as `motion` shows changes.
    /// - Parameter display: The display a toast that confirms nothing in a window is shown on.
    init(motion: Motion, display: @escaping () -> DisplayFrame?, orderIn: @escaping (NSWindow) -> Void) {
        self.motion = motion
        self.display = display
        self.orderIn = orderIn
    }

    /// Shows `title` under a symbol for a moment, then fades it out. A toast already shown
    /// goes at once.
    /// - Parameter window: The window whose command the toast confirms; the toast is shown on
    ///   its screen. Without one, on the screen the presenter was given.
    func show(symbol: NSImage, title: String, over window: NSWindow? = nil) {
        if let current {
            current.dismissal.cancel()
            current.panel.orderOut(nil)
        }
        let panel = Self.makePanel(symbol: symbol, title: title)
        if let frame = window?.screen?.frame ?? display()?.frame {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: (frame.midX - size.width / 2).rounded(), y: (frame.midY - size.height / 2).rounded()))
        }
        NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [.announcement: title])
        orderIn(panel)
        let dismissal = Task { [motion] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            await withCheckedContinuation { (faded: CheckedContinuation<Void, Never>) in
                motion.fade(0.25, { panel.animator().alphaValue = 0 }, { faded.resume() })
            }
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
        }
        current = (panel, dismissal)
    }

    /// The toast's symbol: its own configuration, such as its rendering, kept, at the toast's
    /// size, in the label colour.
    static func symbolView(_ symbol: NSImage) -> NSImageView {
        let imageView = NSImageView()
        imageView.image = symbol.adding(.init(pointSize: Metrics.symbolPointSize, weight: .medium)).opticallyCentred()
        imageView.contentTintColor = .labelColor
        imageView.imageScaling = .scaleNone
        imageView.imageAlignment = .alignCenter
        return imageView
    }

    private static func makePanel(symbol: NSImage, title: String) -> NSPanel {
        // The symbol and the title are placed by their visible shapes: the symbol sits in a
        // fixed box by its optical centre so every symbol lands in the same place, badge or
        // not, and the pair is centered as a group with equal space above the symbol and
        // below the title's last baseline. A longer title makes the toast wider, then wraps.
        let imageView = symbolView(symbol)
        let label = NSTextField(wrappingLabelWithString: title)
        label.font = Metrics.font
        label.textColor = .labelColor
        label.alignment = .center
        label.maximumNumberOfLines = Metrics.titleLines
        // Words wrap; a title longer than two lines ends in an ellipsis on the second.
        label.cell?.truncatesLastVisibleLine = true
        label.preferredMaxLayoutWidth = Metrics.maximumWidth - 2 * Metrics.sideMargin
        let titleSize = label.fittingSize
        // From the first line's baseline to the last's: none for one line, a line's height for two.
        let lineHeight = NSLayoutManager().defaultLineHeight(for: Metrics.font)
        let baselineSpan = ((titleSize.height - lineHeight) / lineHeight).rounded() * lineHeight
        let groupHeight = Metrics.symbolBox + Metrics.spacing + Metrics.capHeight + baselineSpan
        let size = NSSize(
            width: max(Metrics.minimumSide, (titleSize.width + 2 * Metrics.sideMargin).rounded(.up)),
            height: max(Metrics.minimumSide, (groupHeight + 2 * Metrics.verticalMargin).rounded(.up))
        )
        let content = NSView()
        for subview in [imageView, label] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            imageView.topAnchor.constraint(equalTo: content.topAnchor, constant: (size.height - groupHeight) / 2),
            imageView.widthAnchor.constraint(equalToConstant: Metrics.symbolBox),
            imageView.heightAnchor.constraint(equalToConstant: Metrics.symbolBox),
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            label.widthAnchor.constraint(equalToConstant: titleSize.width.rounded(.up)),
            // The title's capital letters start `spacing` below the symbol box.
            label.firstBaselineAnchor.constraint(equalTo: imageView.bottomAnchor, constant: Metrics.spacing + Metrics.capHeight),
        ])
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        // Above the timeline overlay, so confirmations of its actions are visible on it.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let glass = NSGlassEffectView()
        glass.contentView = content
        glass.cornerRadius = 28
        glass.frame = NSRect(origin: .zero, size: size)
        glass.autoresizingMask = [.width, .height]
        panel.contentView?.addSubview(glass)
        return panel
    }
}
