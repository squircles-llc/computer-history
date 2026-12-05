import AppKit
import Testing
@testable import App

@Suite @MainActor struct TimelineZoomControlTests {
    /// Opening the platter must not move the zoom symbol: the control grows to the left
    /// of it, and collapsed it is a circle around it.
    @Test func theSymbolStaysPutWhenThePlatterOpensAndCloses() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = try #require(window.contentView)
        let control = TimelineZoomControl(range: -4...5, value: 3)
        host.addSubview(control)
        NSLayoutConstraint.activate([
            control.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -40),
            control.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            control.heightAnchor.constraint(equalToConstant: 28),
        ])
        host.layoutSubtreeIfNeeded()
        let glassButton = try #require(control.descendants(ofType: NSButton.self).first { $0.bezelStyle == .glass })
        let platterSymbol = try #require(control.descendants(ofType: NSImageView.self).first)
        let slider = try #require(control.descendants(ofType: NSSlider.self).first)
        let platter = try #require(control.descendants(ofType: NSGlassEffectView.self).first)

        // Collapsed: only the standard glass button, and the control is exactly its size.
        #expect(!glassButton.isHidden && platter.isHidden)
        #expect(abs(control.frame.width - glassButton.alignmentRect(forFrame: glassButton.frame).width) < 0.5)
        let buttonInk = try inkBounds(of: glassButton, in: control)

        // Expanded: only the platter, one piece of glass, with the slider left of the symbol.
        control.setExpanded(true, animated: false)
        host.layoutSubtreeIfNeeded()
        #expect(glassButton.isHidden && !platter.isHidden)
        #expect(control.frame.width > 150 && platter.frame == control.bounds)
        #expect(control.frame.maxX == host.bounds.maxX - 40)
        #expect(slider.convert(slider.bounds, to: nil).maxX <= platterSymbol.convert(platterSymbol.bounds, to: nil).minX + 0.5)

        // The symbol is drawn on the same pixels in both states. Positions are measured
        // from the control's trailing edge, which is the edge that stays fixed.
        let platterInk = try inkBounds(of: platterSymbol, in: control)
        #expect(abs(buttonInk.fromTrailing - platterInk.fromTrailing) < 0.26, "horizontal position differs")
        #expect(abs(buttonInk.minY - platterInk.minY) < 0.26, "vertical position differs")
        #expect(abs(buttonInk.width - platterInk.width) < 0.26 && abs(buttonInk.height - platterInk.height) < 0.26, "size differs")

        // A click on the symbol lands on the platter's button, and pressing it collapses
        // the platter. (The symbol's image view must not be the view that is hit.)
        let symbolCenter = platterSymbol.convert(NSPoint(x: platterSymbol.bounds.midX, y: platterSymbol.bounds.midY), to: nil)
        let hit = try #require(host.hitTest(host.convert(symbolCenter, from: nil)) as? NSButton)
        #expect(hit.accessibilityLabel() == "Zoom" && !hit.isBordered)
        hit.performClick(nil)
        // The click animates; the state changes at once.
        #expect(!control.isExpanded)
        control.setExpanded(true, animated: false)

        control.setExpanded(false, animated: false)
        host.layoutSubtreeIfNeeded()
        #expect(!glassButton.isHidden && platter.isHidden)

        // And a click on the collapsed button expands it.
        glassButton.performClick(nil)
        #expect(control.isExpanded)
    }

    private struct Ink { let fromTrailing: CGFloat, minY: CGFloat, width: CGFloat, height: CGFloat }

    /// The box around the pixels a view draws, measured at 4x: its distance from the
    /// container's trailing edge, its bottom, and its size, in points.
    private func inkBounds(of view: NSView, in container: NSView) throws -> Ink {
        let scale = 4
        let size = view.bounds.size
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width.rounded(.up)) * scale, pixelsHigh: Int(size.height.rounded(.up)) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = NSSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        var minX = Int.max, maxX = -1, minRow = Int.max, maxRow = -1
        for row in 0..<bitmap.pixelsHigh {
            for column in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: column, y: row)?.alphaComponent ?? 0) > 0.5 {
                minX = min(minX, column); maxX = max(maxX, column)
                minRow = min(minRow, row); maxRow = max(maxRow, row)
            }
        }
        try #require(maxX >= 0, "the view drew something")
        // Bitmap rows count from the top of the view; convert the box to the container.
        let box = NSRect(
            x: CGFloat(minX) / CGFloat(scale), y: view.isFlipped ? CGFloat(minRow) / CGFloat(scale) : size.height - CGFloat(maxRow + 1) / CGFloat(scale),
            width: CGFloat(maxX - minX + 1) / CGFloat(scale), height: CGFloat(maxRow - minRow + 1) / CGFloat(scale)
        )
        let inContainer = container.convert(box, from: view)
        return Ink(fromTrailing: container.bounds.maxX - inContainer.maxX, minY: inContainer.minY, width: inContainer.width, height: inContainer.height)
    }
}

private extension NSView {
    func descendants<T: NSView>(ofType type: T.Type) -> [T] {
        subviews.flatMap { subview in ((subview as? T).map { [$0] } ?? []) + subview.descendants(ofType: type) }
    }
}
