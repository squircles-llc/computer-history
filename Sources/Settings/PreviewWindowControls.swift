import AppKit

/// AppKit draws these controls offscreen at normal window size. Only their pictures
/// enter the miniature recording, so they take neither input nor keyboard focus.
struct PreviewWindowControls {
    let buttons: NSImage
    let inactiveButtons: NSImage
    let composer: NSImage

    init(appearance: NSAppearance, rightToLeft: Bool) {
        // These are shown at half size on the recorded desktop. One backing
        // pixel per AppKit point suffices even on a Retina display.
        func picture(_ view: NSView) -> NSImage {
            view.appearance = appearance
            view.layoutSubtreeIfNeeded()
            let image = NSImage(size: view.bounds.size)
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return image }
            appearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
            image.addRepresentation(bitmap)
            return image
        }

        let row = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 18))
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        for (index, type) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let button = NSWindow.standardWindowButton(type, for: style) else { continue }
            // Standard titled windows space the centers 23 points apart.
            let x = row.bounds.midX + CGFloat(rightToLeft ? 1 - index : index - 1) * 23
            button.setFrameOrigin(NSPoint(x: x - button.frame.width / 2, y: row.bounds.midY - button.frame.height / 2))
            row.addSubview(button)
        }
        buttons = picture(row)

        for case let button as NSButton in row.subviews { button.isEnabled = false }
        inactiveButtons = picture(row)

        let field = NSTextField()
        field.bezelStyle = .roundedBezel
        field.controlSize = .large
        // Leave space outside the bezel. Caching the field alone can clip its border.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 378, height: 44))
        field.frame = container.bounds.insetBy(dx: 4, dy: 4)
        container.addSubview(field)
        composer = picture(container)
    }
}
