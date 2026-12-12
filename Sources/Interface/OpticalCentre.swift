import AppKit

extension NSImage {
    /// The centre of the blob the image becomes when blurred, in points from the image's
    /// bottom left: its opacity-weighted centre, which a Gaussian blur keeps. Measured on a
    /// render at 8×, where AppKit draws a symbol's outlines where they are. A symbol is
    /// measured in monochrome, by its outlines alone: the opacity its rendering gives a layer
    /// is colour, and one drawing in two colourings stands in one place.
    var opticalCentre: NSPoint {
        // An image that is not a symbol takes no configuration.
        let shape = withSymbolConfiguration(symbolConfiguration.applying(.preferringMonochrome())) ?? self
        let scale = 8
        let width = Int(size.width.rounded(.up)) * scale, height = Int(size.height.rounded(.up)) * scale
        guard width > 0, height > 0, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32
        ), let data = rep.bitmapData else { return NSPoint(x: size.width / 2, y: size.height / 2) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        // Scaled as a screen's backing scales what is drawn, not drawn into a larger rectangle:
        // a symbol drawn into a rectangle eight times its size stands 0.25 points higher.
        NSGraphicsContext.current?.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        shape.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        var total = 0.0, sumX = 0.0, sumY = 0.0
        for row in 0..<height {
            for column in 0..<width {
                let alpha = Double(data[(row * width + column) * 4 + 3])
                guard alpha > 0 else { continue }
                total += alpha
                sumX += alpha * (Double(column) + 0.5)
                // Rows of the bitmap run from the top.
                sumY += alpha * (Double(height - row) - 0.5)
            }
        }
        guard total > 0 else { return NSPoint(x: size.width / 2, y: size.height / 2) }
        return NSPoint(x: sumX / total / Double(scale), y: sumY / total / Double(scale))
    }

    /// The image on a canvas whose centre is the image's optical centre, so that a control that
    /// centres its image centres what the eye sees. A symbol's glyph sits where its font puts
    /// it in the symbol's image, and a glyph's weight is not where its bounds' middle is.
    /// With `horizontally` false the image keeps its width and its place across: for a glyph
    /// in a row, which stands on the row's line and keeps its sides.
    func opticallyCentred(horizontally: Bool = true) -> NSImage {
        let centre = opticalCentre
        // The canvas is a whole number of points, as AppKit lays a symbol's image out, and
        // large enough for the image on either side of its optical centre.
        let canvas = NSSize(
            width: horizontally ? (2 * max(centre.x, size.width - centre.x)).rounded(.up) : size.width,
            height: (2 * max(centre.y, size.height - centre.y)).rounded(.up)
        )
        let origin = NSPoint(x: horizontally ? canvas.width / 2 - centre.x : 0, y: canvas.height / 2 - centre.y)
        let source = self
        let image = NSImage(size: canvas, flipped: false) { _ in
            source.draw(in: NSRect(origin: origin, size: source.size))
            return true
        }
        image.isTemplate = isTemplate
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}
