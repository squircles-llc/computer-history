import AppKit

/// Shows a brief confirmation in the middle of the screen, such as "Marker Added" after a
/// marker is added. It appears over whatever is frontmost and never takes focus.
///
/// Each toast has a window of its own. A window keeps what it last drew until it is drawn
/// again, and the window server shows a window ordered in before AppKit's next pass draws its
/// new content: a toast shown on an earlier toast's window showed the earlier toast first.
final class ToastPresenter {
    private let motion: Motion
    /// The screen a toast is shown on.
    private let screen: () -> NSScreen?
    /// Puts a toast's window on screen, without taking focus.
    private let orderIn: (NSWindow) -> Void
    /// The toast on screen and the task that fades it out.
    private var current: (panel: NSPanel, dismissal: Task<Void, Never>)?

    private static let size = NSSize(width: 132, height: 132)

    private enum Metrics {
        static let symbolPointSize: CGFloat = 46
        /// The square the symbol is centered in.
        static let symbolBox: CGFloat = 56
        /// Space between the symbol box and the top of the title's capital letters.
        static let spacing: CGFloat = 8
        /// Height of the title's capital letters at the system font size.
        static let capHeight: CGFloat = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold).capHeight
    }

    /// A presenter whose toasts fade out as `motion` shows changes.
    init(motion: Motion, screen: @escaping () -> NSScreen?, orderIn: @escaping (NSWindow) -> Void) {
        self.motion = motion
        self.screen = screen
        self.orderIn = orderIn
    }

    /// Shows `title` under a symbol for a moment, then fades it out. A toast already shown
    /// goes at once.
    func show(symbol: NSImage, title: String) {
        if let current {
            current.dismissal.cancel()
            current.panel.orderOut(nil)
        }
        let panel = Self.makePanel(symbol: symbol, title: title)
        if let frame = screen()?.frame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - Self.size.width / 2, y: frame.midY - Self.size.height / 2))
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

    private static func makePanel(symbol: NSImage, title: String) -> NSPanel {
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

        // The symbol and the title are placed by their visible shapes: the symbol sits in a
        // fixed box by its optical centre so every symbol lands in the same place, badge or
        // not, and the pair is centered as a group with equal space above the symbol and
        // below the title's baseline.
        let imageView = NSImageView()
        // The symbol's own configuration, such as its rendering, is kept, at the toast's size.
        let configuration = symbol.symbolConfiguration.applying(.init(pointSize: Metrics.symbolPointSize, weight: .medium))
        imageView.image = symbol.withSymbolConfiguration(configuration)?.opticallyCentred()
        imageView.contentTintColor = .labelColor
        imageView.imageScaling = .scaleNone
        imageView.imageAlignment = .alignCenter
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        let content = NSView()
        for subview in [imageView, label] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(subview)
        }
        let groupHeight = Metrics.symbolBox + Metrics.spacing + Metrics.capHeight
        let top = (size.height - groupHeight) / 2
        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            imageView.topAnchor.constraint(equalTo: content.topAnchor, constant: top),
            imageView.widthAnchor.constraint(equalToConstant: Metrics.symbolBox),
            imageView.heightAnchor.constraint(equalToConstant: Metrics.symbolBox),
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 12),
            // The title's capital letters start `spacing` below the symbol box.
            label.firstBaselineAnchor.constraint(equalTo: imageView.bottomAnchor, constant: Metrics.spacing + Metrics.capHeight),
        ])
        let glass = NSGlassEffectView()
        glass.contentView = content
        glass.cornerRadius = 28
        glass.frame = NSRect(origin: .zero, size: size)
        glass.autoresizingMask = [.width, .height]
        panel.contentView?.addSubview(glass)
        return panel
    }
}
