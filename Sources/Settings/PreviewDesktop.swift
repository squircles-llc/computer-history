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

    struct Frame: Equatable {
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

    static let size = NSSize(width: 468, height: 248)
    private let sample: PreviewMoment
    var end: Date { sample.date }
    private let names: [Window: String]
    private let menus: [String]

    init(moment: PreviewMoment, apps: AppCatalog, strings: SettingsStrings) {
        sample = moment
        names = Dictionary(uniqueKeysWithValues: Window.allCases.map { ($0, apps.name(for: $0.rawValue)) })
        menus = [strings(.file), strings(.view), strings(.window), strings(.help)]
    }

    func image(_ frame: Frame, scale: CGFloat, dark: Bool) -> CGImage? {
        PreviewLandscape.image(sky: .twilight, sun: .at(0.933), size: Self.size, scale: scale, dark: dark) {
            menuBar(of: frame)
            // A window stays where it was left when a different one comes to the front.
            let order: [Window] = switch frame.window {
            case .music: [.messages, .music]
            case .messages: [.music, .messages]
            case .safari: [.music, .messages, .safari]
            }
            for window in order {
                draw(window, in: frame)
            }
        }
    }

    private func menuBar(of frame: Frame) {
        let clock = frame.date.formatted(date: .omitted, time: .shortened)
        let white = NSColor.white
        symbol("apple.logo", x: 13, y: 240, color: white)
        let menuFont = NSFont.systemFont(ofSize: 8, weight: .medium)
        var x: CGFloat = 26
        for (index, item) in ([names[frame.window] ?? ""] + menus).enumerated() {
            let font = index == 0 ? NSFont.systemFont(ofSize: 8, weight: .bold) : menuFont
            let width = (item as NSString).size(withAttributes: [.font: font]).width
            guard x + width < 330 else { break }
            (item as NSString).draw(at: NSPoint(x: x, y: 235), withAttributes: [.font: font, .foregroundColor: white])
            x += width + 13
        }
        let clockWidth = (clock as NSString).size(withAttributes: [.font: menuFont]).width
        x = Self.size.width - 10 - clockWidth
        (clock as NSString).draw(at: NSPoint(x: x, y: 235), withAttributes: [.font: menuFont, .foregroundColor: white])
        for name in ["switch.2", "magnifyingglass", "wifi", "battery.100percent"] {
            x -= 19
            symbol(name, x: x, y: 240, color: white)
        }
    }

    private func draw(_ window: Window, in frame: Frame) {
        let rect: NSRect = switch window {
        case .music: NSRect(x: 45, y: 94, width: 242, height: 130)
        case .messages: NSRect(x: 165, y: 88, width: 243, height: 126)
        case .safari: NSRect(x: 97, y: 89, width: 274, height: 135)
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.translateBy(x: rect.minX, y: rect.minY)
        let shape = NSBezierPath(roundedRect: NSRect(origin: .zero, size: rect.size), xRadius: 10, yRadius: 10)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 12, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        ctx.restoreGState()
        shape.addClip()
        let active = frame.window == window
        let step = active ? frame.step : 0
        switch window {
        case .music: music(step: active ? step : 5)
        case .messages: messages(step: frame.window == .safari ? 5 : step)
        case .safari: safari(step: step)
        }
        if !active {
            NSColor.windowBackgroundColor.withAlphaComponent(0.28).setFill()
            shape.fill()
        }
        for (index, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            (active ? color : .tertiaryLabelColor).setFill()
            NSBezierPath(ovalIn: NSRect(x: 10 + CGFloat(index) * 9, y: rect.height - 15, width: 6, height: 6)).fill()
        }
        NSColor.white.withAlphaComponent(0.4).setStroke()
        shape.stroke()
    }

    private func music(step: Int) {
        symbol("music.note", x: 106, y: 118, color: .systemPink)
        label(names[.music], x: 130, y: 118, width: 36, weight: .semibold)
        symbol("ellipsis.circle", x: 228, y: 118)
        if let cover = PreviewLandscape.albumCover, let ctx = NSGraphicsContext.current?.cgContext {
            let rect = NSRect(x: 12, y: 14, width: 91, height: 91)
            ctx.saveGState()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).addClip()
            ctx.draw(cover, in: rect)
            ctx.restoreGState()
        }
        label(sample.place, x: 172, y: 90, width: 117, size: 12, weight: .semibold)
        label(sample.name, x: 172, y: 75, width: 117, color: .secondaryLabelColor)
        fill(119, 56, 106, 2, radius: 1, color: .quaternaryLabelColor)
        fill(119, 56, 20 + CGFloat(step) * 3, 2, radius: 1, color: .labelColor)
        for (index, control) in ["backward.fill", "pause.fill", "forward.fill"].enumerated() {
            symbol(control, x: 146 + CGFloat(index) * 26, y: 33, size: 13)
        }
    }

    private func messages(step: Int) {
        label(sample.name, x: 121, y: 114, width: 128, weight: .semibold)
        symbol("video", x: 227, y: 114)
        fill(0, 101, 243, 0.5, color: .separatorColor)
        let forReply = step >= 3
        let incomingY: CGFloat = forReply ? 70 : 48
        PersonAvatar.image(picture: nil, name: sample.name, badge: nil, side: 18)
            .draw(in: NSRect(x: 9, y: incomingY, width: 18, height: 18))
        bubble(sample.question, at: incomingY, reply: false)
        if forReply { bubble(sample.place, at: 41, reply: true) }
        symbol("plus.circle.fill", x: 18, y: 18, color: .secondaryLabelColor, size: 13)
        fill(33, 9, 201, 18, radius: 9, color: .quaternarySystemFill)
        symbol("waveform", x: 222, y: 18, color: .secondaryLabelColor)
        if !forReply && step > 0 {
            let length = sample.place.count * step / 2
            let value = String(sample.place.prefix(length))
            let x = 43 + (value as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9)]).width / 2
            label(value, x: min(124, x), y: 18, width: 162)
        }
    }

    private func bubble(_ text: String, at y: CGFloat, reply: Bool) {
        let size = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9)])
        let width = min(184, size.width.rounded(.up) + 18)
        let x: CGFloat = reply ? 232 - width : 33
        fill(x, y, width, 21, radius: 10, color: reply ? .systemBlue : .quaternaryLabelColor)
        label(text, x: x + width / 2, y: y + 10.5, width: width - 12, color: reply ? .white : .labelColor)
    }

    private func safari(step: Int) {
        symbol("chevron.left", x: 49, y: 123)
        symbol("chevron.right", x: 63, y: 123, color: .tertiaryLabelColor)
        fill(77, 115, 137, 16, radius: 8, color: .quaternaryLabelColor)
        label(sample.details.header.host, x: 145, y: 123, width: 124, size: 8)
        symbol("square.and.arrow.up", x: 230, y: 123)
        symbol("plus", x: 245, y: 123)
        symbol("square.on.square", x: 260, y: 123)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        NSRect(x: 0, y: 0, width: 274, height: 111).clip()
        ctx.translateBy(x: 0, y: CGFloat(step) * 11)
        PreviewLandscape.paint(sky: .day, sun: .at(0.75), size: NSSize(width: 274, height: 111), dark: true)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 4, color: NSColor.black.withAlphaComponent(0.7).cgColor)
        label(sample.place, x: 106, y: 69, width: 188, color: .white, size: 22, weight: .bold)
        ctx.restoreGState()
        NSColor.controlBackgroundColor.setFill()
        NSRect(x: 0, y: -100, width: 274, height: 100).fill()
        for (index, sky) in [PreviewLandscape.Sky.sunset, .twilight, .moonlight].enumerated() {
            ctx.saveGState()
            ctx.translateBy(x: CGFloat(index) * 88 + 9, y: -65)
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 80, height: 57), xRadius: 5, yRadius: 5).addClip()
            PreviewLandscape.paint(sky: sky, sun: .at(0.65), size: NSSize(width: 80, height: 57), dark: false)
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
                       size: CGFloat = 9, weight: NSFont.Weight = .regular) {
        guard let text, !text.isEmpty else { return }
        let title = text as NSString
        let nominal = NSFont.systemFont(ofSize: size, weight: weight)
        let scale = min(1, width / title.size(withAttributes: [.font: nominal]).width)
        let font = NSFont.systemFont(ofSize: size * scale, weight: weight)
        let measured = title.size(withAttributes: [.font: font])
        title.draw(at: NSPoint(x: x - measured.width / 2, y: y - measured.height / 2), withAttributes: [.font: font, .foregroundColor: color])
    }

    private func symbol(_ name: String, x: CGFloat, y: CGFloat, color: NSColor = .labelColor, size: CGFloat = 9) {
        let image = LayeredSymbol.system(name).adding(.init(pointSize: size, weight: .medium)).adding(.init(hierarchicalColor: color))
        image.draw(at: NSPoint(x: x - image.size.width / 2, y: y - image.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1)
    }
}
