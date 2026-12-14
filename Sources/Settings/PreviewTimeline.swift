import AppKit
import OSLog

/// Screen and Shortcuts share a timeline. One position moves the recorded picture,
/// the real timeline strip and the time on its glass button.
final class PreviewTimeline: NSView {
    /// Where the recorded picture stands behind the controls.
    enum Room {
        /// It fills the screen.
        case fullScreen
        /// It stands above the controls in the dark room of Cinema Mode.
        case cinema
    }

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

        /// The wallpapers the desktop had over that interval, the latest first. The
        /// evening comes to a dark desktop.
        static func wallpapers(dark: Bool) -> [PreviewLandscape.Wallpaper] {
            dark ? [.night, .dusk, .afternoon] : [.dusk, .afternoon, .morning]
        }

        /// The light of the desktop that far before the end of the recording: a
        /// wallpaper, by its place among those of the interval, and how much of the one
        /// before it lies over it. The day passes evenly from one end to the other.
        static func light(before end: TimeInterval, of count: Int = 3) -> (index: Int, mix: CGFloat) {
            let depth = min(1, max(0, (end - latest) / distance)) * Double(count - 1)
            let index = min(count - 2, Int(depth))
            return (index, depth - Double(index))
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
    /// The recorded display. Its windows keep their places in it wherever it stands.
    private let picture = NSView()
    /// The wallpaper of the moment shown, and over it the one before, as far as the
    /// moment lies toward it.
    private let sky = CALayer()
    private let earlierSky = CALayer()
    private var skyShown: Sky?
    /// How long before the end of the recording the timeline's Now is.
    private let nowOffset: TimeInterval
    private let desktop = CALayer()
    private let theater = Theater()
    private let isStill: Bool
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
    /// A still timeline stays at the middle of the recording.
    init(
        apps: AppCatalog, motion: Motion, recording: PreviewDesktop, room: Room = .fullScreen, isStill: Bool = false,
        gesture: (@MainActor (TimeInterval?) -> Position)? = nil
    ) {
        self.motion = motion
        self.isStill = isStill
        self.recording = recording
        messageTools = recording.makeTools(for: .messages)
        browserTools = recording.makeTools(for: .safari)
        let sample = gesture ?? Position.screen
        self.sample = sample
        position = sample(nil)
        let end = recording.end
        nowOffset = gesture == nil ? 0 : Position.latest
        let now = end.addingTimeInterval(-nowOffset)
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
        picture.autoresizesSubviews = false
        picture.wantsLayer = true
        for layer in [sky, earlierSky, desktop] { picture.layer?.addSublayer(layer) }
        picture.addSubview(messageTools)
        picture.addSubview(browserTools)
        addSubview(picture)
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
        if room == .cinema {
            // The room of the timeline itself, with the picture above these controls.
            let controls = Self.stripHeight + 8 + transport.fittingSize.height
            theater.configure(on: self, enabled: true, controlsInset: controls, animated: false) { .zero }
            // The controls stand on the dark floor, whatever the appearance of Settings.
            transport.appearance = NSAppearance(named: .darkAqua)
        }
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
        let screen = screen
        if picture.frame != screen {
            // The picture is drawn at one size and scaled as a whole to where it stands.
            let size = theater.isEnabled ? PreviewDesktop.size : screen.size
            picture.frame = screen
            picture.bounds = NSRect(origin: .zero, size: size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for layer in [sky, earlierSky, desktop] { layer.frame = picture.bounds }
            CATransaction.commit()
            needsDisplay = true
            updateMotion()
        }
        theater.light?.layout(screen: screen, bounds: bounds)
        edge.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 32)
        let strip = NSRect(x: 0, y: 0, width: bounds.width, height: Self.stripHeight)
        if track.frame != strip { track.frame = strip }
        if track.leadingInset != bounds.midX { track.leadingInset = bounds.midX }
    }

    /// The part of the view the recorded display covers.
    var screen: CGRect {
        guard theater.isEnabled else { return bounds }
        let available = theater.available(in: bounds)
        let scale = min(available.width / PreviewDesktop.size.width, available.height / PreviewDesktop.size.height)
        let size = CGSize(width: PreviewDesktop.size.width * scale, height: PreviewDesktop.size.height * scale)
        return CGRect(x: available.midX - size.width / 2, y: available.midY - size.height / 2, width: size.width, height: size.height)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        showSky()
        guard let frameShown else { return }
        let scale = window?.backingScaleFactor ?? 2
        let image: CGImage?
        if let cached = pictures[frameShown] {
            image = cached
        } else {
            let appearance = effectiveAppearance
            let controls = windowControls ?? PreviewWindowControls(appearance: appearance, rightToLeft: recording.rightToLeft)
            windowControls = controls
            image = recording.image(frameShown, scale: scale, controls: controls)
            if isAnimating { pictures[frameShown] = image }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        desktop.contents = image
        CATransaction.commit()
        guard let light = theater.light else { return }
        // The room is lit by the whole picture: the wallpaper with the windows on it.
        let rect = NSRect(origin: .zero, size: PreviewDesktop.size)
        light.show(PreviewLandscape.image(size: rect.size, scale: scale) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            for layer in [sky, earlierSky, desktop] {
                guard let contents = layer.contents else { continue }
                context.setAlpha(CGFloat(layer.opacity))
                // A layer's contents are an image. Core Foundation types cast unconditionally.
                context.draw(contents as! CGImage, in: rect)
            }
        })
    }

    private struct Sky: Equatable {
        let index: Int
        let dark: Bool
        let size: CGSize
        let scale: CGFloat
    }

    /// Moving the playhead changes only how much of the earlier wallpaper shows.
    private func showSky() {
        let light = Position.light(before: position.secondsBack + nowOffset)
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let next = Sky(index: light.index, dark: dark, size: picture.bounds.size, scale: window?.backingScaleFactor ?? 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if skyShown != next {
            skyShown = next
            let wallpapers = Position.wallpapers(dark: dark)
            sky.contents = wallpapers[light.index].image(size: next.size, scale: next.scale)
            earlierSky.contents = wallpapers[light.index + 1].image(size: next.size, scale: next.scale)
        }
        earlierSky.opacity = Float(light.mix)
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
              !visibleRect.isEmpty, !isStill, !motion.reducesMotion() else {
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
        showSky()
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
