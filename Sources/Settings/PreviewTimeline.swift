import AppKit
import OSLog

/// Screen and Shortcuts share a timeline. One position moves the recorded picture,
/// the real timeline strip and the time on its glass button.
final class PreviewTimeline: NSView {
    /// Distance into the past, and how much of the overlay is visible over the desktop.
    struct Position: Equatable {
        let secondsBack: TimeInterval
        var opacity: CGFloat = 1

        /// Both illustrations travel over the same interval of the same recording.
        /// Shortcuts ends there, so its first scroll starts at Now.
        static let latest: TimeInterval = 31
        static let distance: TimeInterval = 22
        static let duration: TimeInterval = 6

        /// The turn and both ends come to rest without a cut.
        static func progress(at elapsed: TimeInterval) -> CGFloat {
            (1 - cos(elapsed * 2 * .pi / duration)) / 2
        }

        static func screen(at elapsed: TimeInterval?) -> Position {
            let progress = elapsed.map(progress(at:)) ?? 0.5
            return Position(secondsBack: latest + distance * (1 - progress))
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
    private let messageTools: NSView
    private let browserTools: NSView
    private let recording: PreviewDesktop
    private(set) var frameShown: PreviewDesktop.Frame?
    private let motion: Motion
    private let sample: @MainActor (TimeInterval?) -> Position
    private var link: CADisplayLink?
    private var start: CFTimeInterval?
    private var displayOptions: (any NSObjectProtocol)?
    private var visibilityObservers: [any NSObjectProtocol] = []
    private var windowControls: PreviewWindowControls?
    /// The loop visits the same twelve frames on every pass, in both directions.
    /// Keep them only for the visible pane and the current appearance and scale.
    private var pictures: [PreviewDesktop.Frame: CGImage] = [:]
    private var shownSecond = -1
    private(set) var position: Position
    var isAnimating: Bool { link != nil }

    /// Shortcuts supplies the position of its fingers at the same display time.
    init(apps: AppCatalog, motion: Motion, recording: PreviewDesktop, gesture: (@MainActor (TimeInterval?) -> Position)? = nil) {
        self.motion = motion
        self.recording = recording
        messageTools = recording.makeTools(for: .messages)
        browserTools = recording.makeTools(for: .safari)
        let sample = gesture ?? Position.screen
        self.sample = sample
        position = sample(nil)
        let end = recording.end
        let now = gesture == nil ? end : end.addingTimeInterval(-Position.latest)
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
        addSubview(messageTools)
        addSubview(browserTools)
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
        let windows = sessions.enumerated().compactMap { index, app -> FrontWindowRecord? in
            let start = end.addingTimeInterval(Double(index - sessions.count) * 12)
            guard start < now else { return nil }
            return FrontWindowRecord(id: Int64(index), bundleID: app, appName: apps.name(for: app), windowTitle: nil, url: nil,
                                     displayID: 1, startDate: start, endDate: min(now, start.addingTimeInterval(12)), source: "example")
        }
        track.layout = TimelineLayout(windows: windows, now: now)
        track.markerOffsets = [36, 61, 79]
        show(position, move: .jump)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        if let displayOptions { NSWorkspace.shared.notificationCenter.removeObserver(displayOptions) }
        for observer in visibilityObservers { NotificationCenter.default.removeObserver(observer) }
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
            updateMotion()
        }
        edge.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 32)
        let strip = NSRect(x: 0, y: 0, width: bounds.width, height: Self.stripHeight)
        if track.frame != strip { track.frame = strip }
        if track.leadingInset != bounds.midX { track.leadingInset = bounds.midX }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let frameShown else { return }
        let image: CGImage?
        if let cached = pictures[frameShown] {
            image = cached
        } else {
            let appearance = effectiveAppearance
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let controls = windowControls ?? PreviewWindowControls(appearance: appearance, rightToLeft: recording.rightToLeft)
            windowControls = controls
            image = recording.image(frameShown, scale: window?.backingScaleFactor ?? 2, dark: dark, controls: controls)
            if isAnimating { pictures[frameShown] = image }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        desktop.contents = image
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        windowControls = nil
        pictures.removeAll()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pictures.removeAll()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NSWorkspace.shared.notificationCenter
        if let displayOptions { center.removeObserver(displayOptions) }
        displayOptions = nil
        for observer in visibilityObservers { NotificationCenter.default.removeObserver(observer) }
        visibilityObservers.removeAll()
        func observe(_ name: Notification.Name, of object: AnyObject) {
            visibilityObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMotion() }
            })
        }
        if let window {
            observe(NSWindow.didChangeOcclusionStateNotification, of: window)
            if let clip = enclosingScrollView?.contentView {
                observe(NSView.boundsDidChangeNotification, of: clip)
            }
            displayOptions = center.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMotion() }
            }
        }
        updateMotion()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateMotion()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateMotion()
    }

    private func updateMotion() {
        guard window?.occlusionState.contains(.visible) == true, !isHiddenOrHasHiddenAncestor,
              !visibleRect.isEmpty, !motion.reducesMotion() else {
            if let link {
                link.invalidate()
                self.link = nil
                start = nil
                pictures.removeAll()
                show(sample(nil), move: .jump)
            }
            return
        }
        guard link == nil else { return }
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
        let frame = PreviewDesktop.Frame(at: track.layout.duration - seconds, in: track.layout)
        if frameShown != frame {
            if frame == nil {
                Logger(subsystem: "Settings", category: "PreviewTimeline").fault("The playhead in Settings has no recorded window.")
            }
            messageTools.isHidden = frame?.window != .messages
            browserTools.isHidden = frame?.window != .safari
            frameShown = frame
            needsDisplay = true
        }
        if track.alphaValue != position.opacity {
            for view in [track, transport, edge] { view.alphaValue = position.opacity }
        }
    }
}
