import AppKit

/// Screen and Shortcuts share a timeline. One position moves the recorded picture,
/// the real timeline strip and the time on its glass button.
final class PreviewTimeline: NSView {
    /// Distance into the past, and how much of the overlay is visible over the desktop.
    struct Position: Equatable {
        let secondsBack: TimeInterval
        var opacity: CGFloat = 1

        /// Screen stays in the recording, with a full strip on either side of the playhead.
        /// A nil time asks for a single still in the middle of the sweep.
        static func screen(at elapsed: TimeInterval?) -> Position {
            guard let elapsed else { return Position(secondsBack: 42) }
            return Position(secondsBack: 42 + 11 * cos(elapsed * .pi / 3))
        }

        /// In Shortcuts the desktop is wider than the display. Moving the crop instead of the view
        /// keeps the picture sharp and lets the compositor pan by fractions of a point.
        var crop: CGRect {
            let width: CGFloat = 0.625
            return CGRect(x: (1 - width) * (1 - secondsBack / 60), y: 0, width: width, height: 1)
        }
    }

    // The strip ends at the recorded display’s last pixel, as it does on the Mac.
    private static let stripHeight: CGFloat = 44
    private let track: TimelineTrackView
    private let edge = TimelineEdgeEffectView()
    private let time: TitledButton
    private let forward: NSButton
    private let transport: NSStackView
    private let formatter: MomentFormatter
    private let desktop = CALayer()
    private let recording: PreviewDesktop?
    private(set) var frameShown: PreviewDesktop.Frame?
    private let motion: Motion
    private let sample: @MainActor (TimeInterval?) -> Position
    private var link: CADisplayLink?
    private var start: CFTimeInterval?
    private var displayOptions: (any NSObjectProtocol)?
    private var shownSecond = -1
    private(set) var position: Position
    var isAnimating: Bool { link != nil }

    /// Shortcuts supplies the position of its fingers at the same display time.
    init(apps: AppCatalog, motion: Motion, recording: PreviewDesktop? = nil, sample: @escaping @MainActor (TimeInterval?) -> Position = Position.screen) {
        self.motion = motion
        self.recording = recording
        self.sample = sample
        position = sample(nil)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        formatter = MomentFormatter(now: now)
        track = TimelineTrackView(motion: motion)
        track.catalog = apps
        let buttons = TimelineViewController.makeTransport(in: nil)
        time = buttons.time
        forward = buttons.now
        time.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        transport = NSStackView(views: [buttons.play, time, forward])
        transport.spacing = 6
        super.init(frame: .zero)
        userInterfaceLayoutDirection = .leftToRight
        transport.userInterfaceLayoutDirection = .leftToRight
        for button in [buttons.play, time, forward] { button.userInterfaceLayoutDirection = .leftToRight }
        track.userInterfaceLayoutDirection = .leftToRight
        track.appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(desktop)
        addSubview(edge)
        addSubview(track)
        addSubview(transport)
        transport.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            transport.centerXAnchor.constraint(equalTo: centerXAnchor),
            transport.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -(Self.stripHeight + 8)),
            transport.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -20),
            buttons.play.heightAnchor.constraint(equalTo: time.heightAnchor),
            forward.heightAnchor.constraint(equalTo: time.heightAnchor),
        ])

        let sessions = ["com.apple.finder", "com.apple.Safari", "com.apple.mail"]
            + PreviewDesktop.Window.allCases.map(\.rawValue)
            + ["com.apple.Photos", "com.apple.finder"]
        let windows = sessions.enumerated().map { index, app in
            let start = now.addingTimeInterval(Double(index - sessions.count) * 12)
            return FrontWindowRecord(id: Int64(index), bundleID: app, appName: apps.name(for: app), windowTitle: nil, url: nil,
                                     displayID: 1, startDate: start, endDate: start.addingTimeInterval(12), source: "example")
        }
        track.layout = TimelineLayout(windows: windows, now: now)
        track.markerOffsets = [36, 61, 79]
        show(position, move: .jump)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        if let displayOptions { NSWorkspace.shared.notificationCenter.removeObserver(displayOptions) }
        link?.invalidate()
    }

    override func layout() {
        super.layout()
        if desktop.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            desktop.frame = bounds
            CATransaction.commit()
            needsDisplay = true
        }
        edge.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 32)
        let strip = NSRect(x: 0, y: 0, width: bounds.width, height: Self.stripHeight)
        if track.frame != strip { track.frame = strip }
        if track.leadingInset != bounds.midX { track.leadingInset = bounds.midX }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let scale = window?.backingScaleFactor ?? 2
        let image: CGImage?
        if let recording, let frameShown {
            image = recording.image(frameShown, scale: scale, dark: dark)
        } else {
            let size = NSSize(width: bounds.width / position.crop.width, height: bounds.height)
            image = PreviewLandscape.image(sky: .twilight, sun: .at(0.5), size: size, scale: scale, dark: dark)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        desktop.contents = image
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NSWorkspace.shared.notificationCenter
        if let displayOptions { center.removeObserver(displayOptions) }
        displayOptions = nil
        if window != nil {
            displayOptions = center.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMotion() }
            }
        }
        updateMotion()
    }

    private func updateMotion() {
        link?.invalidate()
        link = nil
        start = nil
        guard window != nil, !motion.reducesMotion() else {
            show(sample(nil), move: .jump)
            return
        }
        show(sample(0), move: .jump)
        let link = displayLink(target: self, selector: #selector(advance(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func advance(_ link: CADisplayLink) {
        let origin = start ?? link.targetTimestamp
        start = origin
        show(sample(link.targetTimestamp - origin), move: .continuous)
    }

    /// The playhead is the tick in the middle. Earlier bars slide to the right under it.
    private func show(_ position: Position, move: TimelineTrackView.Move) {
        self.position = position
        let seconds = position.secondsBack
        let second = seconds == 0 ? 0 : max(1, Int(seconds))
        if shownSecond != second {
            shownSecond = second
            time.title = second == 0 ? TimelineViewController.nowTitle : formatter.string(for: formatter.now.addingTimeInterval(-seconds), toTheSecond: true)
            // Keep the space so the time stays centred at Now.
            forward.alphaValue = second == 0 ? 0 : 1
        }
        let x = (track.layout.duration - seconds) * track.pointsPerSecond
        if case .jump = move {
            track.scroll(to: x, .jump)
        } else if x != track.scrollX {
            track.scroll(to: x, move)
        }
        if recording != nil {
            let frame = PreviewDesktop.Frame(at: track.layout.duration - seconds, in: track.layout)
            if frameShown != frame {
                frameShown = frame
                needsDisplay = true
            }
        } else if desktop.contentsRect != position.crop {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            desktop.contentsRect = position.crop
            CATransaction.commit()
        }
        if track.alphaValue != position.opacity {
            for view in [track, transport, edge] { view.alphaValue = position.opacity }
        }
    }
}
