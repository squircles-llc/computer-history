import CoreGraphics

/// Renders the small picture of a search result: the part of the frame around the match.
nonisolated enum SearchThumbnail {
    static let pointSize = CGSize(width: 196, height: 136)
    /// Fraction of the frame's width shown in a thumbnail around a short line, chosen so text
    /// stays readable. A longer line widens the part shown until the whole line fits.
    private static let visibleWidthFraction: CGFloat = 0.15
    /// The space kept on each side of a matched line, in heights of the line.
    private static let lineMargin: CGFloat = 1
    /// How much wider and taller than a matched picture the part shown is.
    private static let pictureMargin: CGFloat = 1.25

    /// Where the parts of a thumbnail go, in pixels of the thumbnail with a bottom-left origin.
    struct Layout: Equatable {
        /// The part of the frame shown, in pixels of the frame with a top-left origin.
        let crop: CGRect
        /// Where that part is drawn; it covers the thumbnail and may overflow it, or, around a
        /// line wider than the thumbnail's shape allows, is the whole frame fitted inside it.
        let drawRect: CGRect
        /// The outlines around what was found.
        let outlines: [CGRect]
    }

    /// The thumbnail of a frame of `imageSize` pixels: around the first line that matched, the
    /// whole line with a margin, or around the picture that matched, or the whole frame.
    static func layout(imageSize: CGSize, matches: [CGRect], pictureBox: CGRect?, scale: CGFloat) -> Layout {
        let size = CGSize(width: (pointSize.width * scale).rounded(.down), height: (pointSize.height * scale).rounded(.down))
        let aspect = pointSize.width / pointSize.height
        var crop = CGRect(origin: .zero, size: imageSize)
        var center: CGPoint?
        var cropWidth = imageSize.width * visibleWidthFraction
        if let match = matches.first {
            center = CGPoint(x: match.midX, y: match.midY)
            // Every word of the line, which is where the words searched for may stand.
            let margin = match.height * imageSize.height * lineMargin
            cropWidth = max(cropWidth, match.width * imageSize.width + 2 * margin)
        } else if let pictureBox, pictureBox != Self.wholeFrame {
            // The whole picture with some of what is around it, and never closer than text is shown.
            center = CGPoint(x: pictureBox.midX, y: pictureBox.midY)
            cropWidth = max(
                cropWidth, pictureBox.width * imageSize.width * pictureMargin, pictureBox.height * imageSize.height * pictureMargin * aspect
            )
        }
        // A line wider than the thumbnail's shape allows at the frame's full height: the whole
        // frame is shown, fitted rather than filled, so that no end of the line is cut off.
        let fitsWhole = !matches.isEmpty && cropWidth > min(imageSize.width, imageSize.height * aspect)
        if let center, !fitsWhole {
            cropWidth = min(cropWidth, imageSize.width, imageSize.height * aspect)
            let cropHeight = cropWidth / aspect
            crop = CGRect(
                x: min(max(center.x * imageSize.width - cropWidth / 2, 0), imageSize.width - cropWidth),
                y: min(max(center.y * imageSize.height - cropHeight / 2, 0), imageSize.height - cropHeight),
                width: cropWidth, height: cropHeight
            )
        }
        // Fill the thumbnail, cropping the overflow when the whole frame is shown, except
        // around a line too wide to be cropped.
        let fill = fitsWhole ? min(size.width / crop.width, size.height / crop.height) : max(size.width / crop.width, size.height / crop.height)
        let drawSize = CGSize(width: crop.width * fill, height: crop.height * fill)
        let drawRect = CGRect(
            origin: CGPoint(x: (size.width - drawSize.width) / 2, y: (size.height - drawSize.height) / 2), size: drawSize
        )
        // An outline marks a part of the screen. A picture that is the whole screen has none,
        // and one that reaches the thumbnail's edge keeps its outline inside it.
        let inside = CGRect(origin: .zero, size: size).insetBy(dx: outlineWidth * scale, dy: outlineWidth * scale)
        let outlines = (matches + [pictureBox].compactMap(\.self).filter { $0 != Self.wholeFrame }).compactMap { found -> CGRect? in
            // What was found has a top-left origin; the thumbnail's origin is bottom-left.
            let rect = CGRect(
                x: drawRect.minX + (found.minX * imageSize.width - crop.minX) * fill,
                y: drawRect.minY + drawSize.height - (found.maxY * imageSize.height - crop.minY) * fill,
                width: found.width * imageSize.width * fill, height: found.height * imageSize.height * fill
            ).insetBy(dx: -3 * scale, dy: -2 * scale).intersection(inside)
            return rect.isNull || rect.isEmpty ? nil : rect
        }
        return Layout(crop: crop, drawRect: drawRect, outlines: outlines)
    }

    private static let wholeFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let outlineWidth: CGFloat = 1.5

    @concurrent
    static func render(frame image: CGImage, matches: [CGRect], pictureBox: CGRect? = nil, scale: CGFloat) async -> CGImage? {
        let layout = layout(
            imageSize: CGSize(width: image.width, height: image.height), matches: matches, pictureBox: pictureBox, scale: scale
        )
        guard let cropped = image.cropping(to: layout.crop),
              let context = CGContext(
                  data: nil, width: Int(pointSize.width * scale), height: Int(pointSize.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
              )
        else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: layout.drawRect)
        context.setStrokeColor(CGColor(srgbRed: 1, green: 0.84, blue: 0.3, alpha: 1))
        context.setLineWidth(outlineWidth * scale)
        for outline in layout.outlines {
            context.addPath(CGPath(roundedRect: outline, cornerWidth: 3 * scale, cornerHeight: 3 * scale, transform: nil))
        }
        context.strokePath()
        return context.makeImage()
    }
}
