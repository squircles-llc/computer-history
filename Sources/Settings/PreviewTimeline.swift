import AppKit

/// A short timeline of invented windows. The strip, glass bars, ticks, time and soft
/// edge are the overlay's own. The pictures behind them are illustrations.
final class PreviewTimeline: NSView {
    private let track: TimelineTrackView
    private let edge = TimelineEdgeEffectView()
    private let time: TitledButton
    private let transport: NSStackView
    private let formatter: MomentFormatter
    private let pictures = [
        PreviewLandscape(sky: .day, sun: .at(0.74)),
        PreviewLandscape(sky: .sunset, sun: .at(0.28)),
        PreviewLandscape(sky: .twilight, sun: .at(0.66)),
    ]
    private var shownSecond = -1

    init(apps: AppCatalog, motion: Motion) {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        formatter = MomentFormatter(now: now)
        track = TimelineTrackView(motion: motion, apps: apps)
        let play = NSButton.glass(symbol: NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil), shape: .circle, target: nil, action: nil)
        time = TitledButton.glass(title: formatter.string(for: now.addingTimeInterval(-32)), target: nil, action: nil)
        time.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(scale: .small))
        time.imagePosition = .imageTrailing
        time.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let forward = NSButton.glass(symbol: NSImage(systemSymbolName: "arrow.right", accessibilityDescription: nil), shape: .circle, target: nil, action: nil)
        forward.bezelColor = .controlAccentColor
        for button in [play, time, forward] {
            button.controlSize = .regular
            button.refusesFirstResponder = true
        }
        transport = NSStackView(views: [play, time, forward])
        transport.spacing = 6
        super.init(frame: .zero)
        userInterfaceLayoutDirection = .leftToRight
        transport.userInterfaceLayoutDirection = .leftToRight
        track.userInterfaceLayoutDirection = .leftToRight
        track.appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.masksToBounds = true
        for picture in pictures { addSubview(picture) }
        addSubview(edge)
        addSubview(track)
        addSubview(transport)
        transport.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            transport.centerXAnchor.constraint(equalTo: centerXAnchor),
            transport.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -50),
            transport.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -20),
        ])

        let sessions = ["com.apple.mail", "com.apple.Music", "com.apple.MobileSMS", "com.apple.Safari", "com.apple.Photos", "com.apple.finder"]
        let windows = sessions.enumerated().map { index, app in
            let start = now.addingTimeInterval(Double(index - sessions.count) * 12)
            return FrontWindowRecord(id: Int64(index), bundleID: app, appName: apps.name(for: app), windowTitle: nil, url: nil,
                                     displayID: 1, startDate: start, endDate: start.addingTimeInterval(12), source: "example")
        }
        track.layout = TimelineLayout(windows: windows, now: now)
        track.markerOffsets = [25, 46]
        show(secondsBack: 32, opacity: 1, jumping: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        for picture in pictures { picture.frame = bounds }
        edge.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 32)
        track.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 44)
        if track.leadingInset != bounds.midX { track.leadingInset = bounds.midX }
    }

    /// The overlay opens at the present and scrolls back by the distance already swiped.
    func show(secondsBack: Double, opacity: CGFloat, jumping: Bool) {
        let second = Int(secondsBack)
        if shownSecond != second {
            shownSecond = second
            let index = min(second / 12, pictures.count - 1)
            for (i, picture) in pictures.enumerated() { picture.isHidden = i > 0 && i != index }
            time.title = formatter.string(for: formatter.now.addingTimeInterval(-Double(max(second, 1))), toTheSecond: true)
        }
        let x = (track.layout.duration - secondsBack) * track.pointsPerSecond
        if x != track.scrollX { track.scroll(to: x, jumping ? .jump : .continuous) }
        if track.alphaValue != opacity {
            // Closing reveals the desktop again before the loop rewinds.
            for view in [track, transport, edge] { view.alphaValue = opacity }
            for picture in pictures.dropFirst() { picture.alphaValue = opacity }
        }
    }
}
