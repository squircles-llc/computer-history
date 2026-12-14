import AppKit

/// The recording in Screen is a visit to the bay in the other examples. The foreground
/// window comes from the very span that draws the bar under the playhead. Like the recorder,
/// the example keeps a new picture every two seconds, even when the strip moves every refresh.
struct PreviewDesktop {
    enum Window: String, CaseIterable {
        case music = "com.apple.Music"
        case messages = "com.apple.MobileSMS"
        case safari = "com.apple.Safari"
    }

    struct Frame: Hashable {
        let window: Window
        let step: Int
        let date: Date

        init?(at offset: TimeInterval, in layout: TimelineLayout) {
            guard let span = layout.spans.last(where: { $0.offset <= offset }),
                  let window = Window(rawValue: span.bundleID) else { return nil }
            self.window = window
            step = Int((offset - span.offset) / 2)
            date = span.start.addingTimeInterval(Double(step * 2))
        }
    }

    static let size = NSSize(width: 468, height: 276)
    private let sample: PreviewMoment
    var end: Date { sample.date }
    private let names: [Window: String]
    private let menus: [String]
    let rightToLeft: Bool

    init(moment: PreviewMoment, apps: AppCatalog, strings: SettingsStrings) {
        sample = moment
        rightToLeft = NSApp.userInterfaceLayoutDirection == .rightToLeft
        names = Dictionary(uniqueKeysWithValues: Window.allCases.map { ($0, apps.name(for: $0.rawValue)) })
        menus = [strings(.file), strings(.view), strings(.window), strings(.help)]
    }

    /// The menu bar and the windows on nothing. The wallpaper behind them changes with
    /// the time of day, between one picture of the windows and the next.
    func image(_ frame: Frame, scale: CGFloat, controls: PreviewWindowControls) -> CGImage? {
        PreviewLandscape.image(size: Self.size, scale: scale) {
            menuBar(of: frame)
            // Each window keeps its place when another window comes to the front.
            let order: [Window] = switch frame.window {
            case .music: [.messages, .music]
            case .messages: [.music, .messages]
            case .safari: [.music, .messages, .safari]
            }
            for window in order { draw(window, in: frame, controls: controls) }
        }
    }

    /// Window chrome follows the interface language. The recording itself and its
    /// playback controls keep their physical direction.
    private func leading(_ x: CGFloat, width: CGFloat = 0, in available: CGFloat) -> CGFloat {
        rightToLeft ? available - x - width : x
    }

    private func menuBar(of frame: Frame) {
        let clock = frame.date.formatted(date: .omitted, time: .shortened)
        let white = NSColor.white
        symbol("apple.logo", x: leading(13, in: Self.size.width), y: Self.size.height - 8, color: white)
        let menuFont = NSFont.systemFont(ofSize: 8, weight: .medium)
        var x: CGFloat = 26
        for (index, item) in ([names[frame.window] ?? ""] + menus).enumerated() {
            let font = index == 0 ? NSFont.systemFont(ofSize: 8, weight: .bold) : menuFont
            let width = (item as NSString).size(withAttributes: [.font: font]).width
            guard x + width < 330 else { break }
            (item as NSString).draw(at: NSPoint(x: leading(x, width: width, in: Self.size.width), y: Self.size.height - 13), withAttributes: [.font: font, .foregroundColor: white])
            x += width + 13
        }
        let clockWidth = (clock as NSString).size(withAttributes: [.font: menuFont]).width
        x = Self.size.width - 10 - clockWidth
        (clock as NSString).draw(at: NSPoint(x: leading(x, width: clockWidth, in: Self.size.width), y: Self.size.height - 13), withAttributes: [.font: menuFont, .foregroundColor: white])
        for name in ["wifi", "battery.100percent"] {
            x -= 19
            symbol(name, x: leading(x, in: Self.size.width), y: Self.size.height - 8, color: white)
        }
    }

    /// Native glass controls and the recorded picture share these coordinates.
    private func windowRect(_ window: Window) -> NSRect {
        let rect: NSRect = switch window {
        case .music: NSRect(x: 54, y: 105, width: 138, height: 138)
        case .messages: NSRect(x: 165, y: 95, width: 245, height: 138)
        case .safari: NSRect(x: 82, y: 109, width: 274, height: 138)
        }
        return NSRect(x: leading(rect.minX, width: rect.width, in: Self.size.width), y: rect.minY, width: rect.width, height: rect.height)
    }

    /// The page, window buttons and live controls share the same title bar.
    func titleBar(_ window: Window) -> NSRect {
        let bounds = NSRect(origin: .zero, size: windowRect(window).size)
        return bounds.divided(atDistance: window == .safari ? 27 : 25, from: .maxYEdge).slice
    }

    func windowButtonsRect(_ window: Window) -> NSRect {
        let bar = titleBar(window)
        let size = NSSize(width: 32, height: 9)
        return NSRect(x: leading(8, width: size.width, in: bar.width), y: bar.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// Render each bezel in the window server. A cached bitmap cannot carry the glass.
    /// The toolbar uses one row of system buttons with a common center and height.
    func makeTools(for window: Window) -> NSView {
        let rect = windowRect(window)
        let tools = NSView(frame: rect)
        let height: CGFloat = 18
        let centerY = window == .messages ? 17 : titleBar(window).midY
        func button(_ image: String?, x: CGFloat, width: CGFloat = 18, enabled: Bool = true) {
            let button = NSButton()
            button.bezelStyle = .glass
            button.borderShape = width == height ? .circle : .capsule
            button.controlSize = .mini
            button.refusesFirstResponder = true
            button.setAccessibilityElement(false)
            if let image {
                button.image = LayeredSymbol.system(image)
                button.imagePosition = .imageOnly
            } else {
                button.title = sample.details.header.host ?? ""
                button.font = .systemFont(ofSize: 8)
            }
            button.isEnabled = enabled
            button.frame = NSRect(x: leading(x, width: width, in: rect.width), y: centerY - height / 2, width: width, height: height)
            tools.addSubview(button)
        }
        if window == .messages {
            button("plus", x: 7)
        } else if window == .safari {
            button("chevron.backward", x: 46)
            button("chevron.forward", x: 68, enabled: false)
            button(nil, x: 92, width: 150)
            button("square.and.arrow.up", x: 248)
        }
        return tools
    }

    private func draw(_ window: Window, in frame: Frame, controls: PreviewWindowControls) {
        let rect = windowRect(window)
        let active = window == frame.window
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.translateBy(x: rect.minX, y: rect.minY)
        let shape = NSBezierPath(continuousRect: NSRect(origin: .zero, size: rect.size), radius: 10)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: active ? -4 : -2), blur: active ? 12 : 6,
                      color: NSColor.black.withAlphaComponent(active ? 0.32 : 0.15).cgColor)
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        ctx.restoreGState()
        shape.lineWidth = 0.5
        NSColor.black.withAlphaComponent(0.22).setStroke()
        shape.stroke()
        shape.addClip()
        switch window {
        case .music: music(step: active ? frame.step : 5, size: rect.size)
        case .messages:
            messages(frame: frame, controls: controls)
        case .safari: safari(step: frame.step)
        }
        if !active {
            NSColor.windowBackgroundColor.withAlphaComponent(0.15).setFill()
            shape.fill()
        }
        let buttons = active ? controls.buttons : controls.inactiveButtons
        buttons.draw(in: windowButtonsRect(window))
        shape.lineWidth = 1
        NSColor.white.withAlphaComponent(0.25).setStroke()
        shape.stroke()
    }

    private func music(step: Int, size: NSSize) {
        PreviewLandscape.paint(sky: .sunset, sun: 0.68, size: size, dark: false)
        // The transport sits over the artwork. Shade the part behind the title
        // and controls so they stay legible through both appearances.
        let shade = NSColor(srgbRed: 0.16, green: 0.10, blue: 0.26, alpha: 1)
        let rose = NSColor(srgbRed: 0.40, green: 0.22, blue: 0.32, alpha: 1)
        NSGradient(colors: [shade, shade.withAlphaComponent(0.92), rose.withAlphaComponent(0.86), rose.withAlphaComponent(0)])?
            .draw(in: NSRect(x: 0, y: 0, width: size.width, height: 89), angle: 90)
        let margin: CGFloat = 8
        let width = size.width - 2 * margin
        let secondary = NSColor.white.withAlphaComponent(0.82)
        label(sample.place, x: size.width / 2, y: 57, width: width, color: .white, size: 11, weight: .semibold)
        label(sample.name, x: size.width / 2, y: 45, width: width, color: secondary, size: 8)

        let seconds = 54 + step * 2
        let duration = 207
        fill(margin, 34, width, 2, radius: 1, color: .white.withAlphaComponent(0.35))
        fill(margin, 34, width * CGFloat(seconds) / CGFloat(duration), 2, radius: 1, color: .white)
        for (index, control) in ["backward.fill", "pause.fill", "forward.fill"].enumerated() {
            symbol(control, x: 42 + CGFloat(index) * 27, y: 17, color: .white, size: 12)
        }
    }

    private func messages(frame: Frame, controls: PreviewWindowControls) {
        let width = windowRect(.messages).width
        let mid = width / 2
        NSColor.textBackgroundColor.setFill()
        NSRect(x: 0, y: 0, width: width, height: 138).fill()
        PersonAvatar.image(picture: nil, name: sample.name, badge: nil, side: 22)
            .draw(in: NSRect(x: mid - 11, y: 110, width: 22, height: 22))
        label(sample.name, x: mid, y: 102, width: 130, size: 8, weight: .semibold)

        // The question arrives when Messages comes to the front. By the time the
        // website opens, the reply has already been sent.
        let sent = frame.window == .safari || (frame.window == .messages && frame.step >= 3)
        if frame.window != .music { bubble(sample.question, at: sent ? 65 : 52, reply: false) }
        if sent { bubble(sample.place, at: 38, reply: true) }
        let input = leading(30, width: 185, in: width)
        controls.composer.draw(in: NSRect(x: input - 2, y: 6, width: 189, height: 22))
        symbol("face.smiling", x: leading(229, in: width), y: 17, color: .secondaryLabelColor, size: 12)
        let action = leading(205, in: width)
        if frame.window == .messages && !sent && frame.step > 0 {
            let value = String(sample.place.prefix(sample.place.count * frame.step / 2))
            label(value, x: input + (rightToLeft ? 100 : 85), y: 17, width: 154, alignedToStart: true)
            fill(action - 6.5, 10.5, 13, 13, radius: 6.5, color: .systemBlue)
            symbol("arrow.up", x: action, y: 17, color: .white, size: 8)
        } else {
            symbol("waveform", x: action, y: 17, color: .secondaryLabelColor)
        }
    }

    private func bubble(_ text: String, at y: CGFloat, reply: Bool) {
        let size = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9)])
        let width = min(184, size.width.rounded(.up) + 18)
        let margin: CGFloat = 12
        let available = windowRect(.messages).width
        let x = leading(reply ? available - margin - width : margin, width: width, in: available)
        let color: NSColor = reply ? .systemBlue : .quaternaryLabelColor
        let shape = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: 21), xRadius: 10, yRadius: 10)
        let left = reply == rightToLeft
        func point(_ dx: CGFloat, _ dy: CGFloat) -> NSPoint {
            NSPoint(x: left ? x + dx : x + width - dx, y: y + dy)
        }
        let tail = NSBezierPath()
        tail.move(to: point(0, 11))
        tail.curve(to: point(-3, 0), controlPoint1: point(0, 4), controlPoint2: point(0, 2))
        tail.curve(to: point(7, 3), controlPoint1: point(1, 0), controlPoint2: point(4, 1))
        tail.close()
        color.setFill()
        NSBezierPath(cgPath: shape.cgPath.union(tail.cgPath)).fill()
        label(text, x: x + width / 2, y: y + 10.5, width: width - 12, color: reply ? .white : .labelColor)
    }

    private func safari(step: Int) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        let bar = titleBar(.safari)
        let page = NSRect(x: 0, y: 0, width: bar.width, height: bar.minY)
        page.clip()
        ctx.translateBy(x: 0, y: CGFloat(step) * 11)
        PreviewLandscape.paint(sky: .day, sun: 0.82, size: page.size, dark: true)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 4, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        label(sample.place, x: page.midX, y: 67, width: 188, color: .white, size: 22, weight: .bold)
        ctx.restoreGState()
        NSColor.controlBackgroundColor.setFill()
        NSRect(x: 0, y: -100, width: page.width, height: 100).fill()
        for (index, sky) in [PreviewLandscape.Sky.sunset, .twilight, .moonlight].enumerated() {
            ctx.saveGState()
            ctx.translateBy(x: CGFloat(index) * 88 + 9, y: -65)
            NSBezierPath(continuousRect: NSRect(x: 0, y: 0, width: 80, height: 57), radius: 5).addClip()
            PreviewLandscape.paint(sky: sky, sun: 0.65, size: NSSize(width: 80, height: 57), dark: false)
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    private func fill(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, radius: CGFloat = 0, color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: height), xRadius: radius, yRadius: radius).fill()
    }

    /// A miniature desktop scales its type with the translated title instead of clipping it.
    private func label(_ text: String?, x: CGFloat, y: CGFloat, width: CGFloat, color: NSColor = .labelColor,
                       size: CGFloat = 9, weight: NSFont.Weight = .regular, alignedToStart: Bool = false) {
        guard let text, !text.isEmpty else { return }
        let title = text as NSString
        let nominal = NSFont.systemFont(ofSize: size, weight: weight)
        let scale = min(1, width / title.size(withAttributes: [.font: nominal]).width)
        let font = NSFont.systemFont(ofSize: size * scale, weight: weight)
        let measured = title.size(withAttributes: [.font: font])
        let center = alignedToStart ? x + (rightToLeft ? 1 : -1) * (width - measured.width) / 2 : x
        title.draw(at: NSPoint(x: center - measured.width / 2, y: y - measured.height / 2), withAttributes: [.font: font, .foregroundColor: color])
    }

    private func symbol(_ name: String, x: CGFloat, y: CGFloat, color: NSColor = .labelColor, size: CGFloat = 9) {
        let image = LayeredSymbol.system(name).adding(.init(pointSize: size, weight: .medium)).adding(.init(hierarchicalColor: color))
        image.draw(at: NSPoint(x: x - image.size.width / 2, y: y - image.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1)
    }
}
