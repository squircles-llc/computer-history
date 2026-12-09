import CoreGraphics

/// Renders the small picture of a search result: the part of the frame around the match.
nonisolated enum SearchThumbnail {
    static let pointSize = CGSize(width: 196, height: 136)
    /// Fraction of the frame's width shown in a thumbnail, chosen so text stays readable.
    private static let visibleWidthFraction: CGFloat = 0.15
    /// How much wider and taller than a matched picture the part shown is.
    private static let pictureMargin: CGFloat = 1.25

    @concurrent
    static func render(frame image: CGImage, matches: [CGRect], pictureBox: CGRect? = nil, scale: CGFloat) async -> CGImage? {
        let width = Int(pointSize.width * scale)
        let height = Int(pointSize.height * scale)
        let imageSize = CGSize(width: image.width, height: image.height)
        // Crop around the first match, or show the whole frame when there is none.
        var crop = CGRect(origin: .zero, size: imageSize)
        if let match = matches.first {
            let cropWidth = imageSize.width * visibleWidthFraction
            let cropHeight = cropWidth * pointSize.height / pointSize.width
            crop = CGRect(
                x: match.midX * imageSize.width - cropWidth / 2, y: match.midY * imageSize.height - cropHeight / 2,
                width: cropWidth, height: cropHeight
            )
            crop.origin.x = min(max(crop.minX, 0), imageSize.width - cropWidth)
            crop.origin.y = min(max(crop.minY, 0), imageSize.height - cropHeight)
        } else if let pictureBox {
            // The whole picture with some of what is around it, and never closer than text is shown.
            let aspect = pointSize.width / pointSize.height
            let wanted = max(
                imageSize.width * visibleWidthFraction, pictureBox.width * imageSize.width * pictureMargin,
                pictureBox.height * imageSize.height * pictureMargin * aspect
            )
            let cropWidth = min(wanted, imageSize.width, imageSize.height * aspect)
            let cropHeight = cropWidth / aspect
            crop = CGRect(
                x: pictureBox.midX * imageSize.width - cropWidth / 2, y: pictureBox.midY * imageSize.height - cropHeight / 2,
                width: cropWidth, height: cropHeight
            )
            crop.origin.x = min(max(crop.minX, 0), imageSize.width - cropWidth)
            crop.origin.y = min(max(crop.minY, 0), imageSize.height - cropHeight)
        }
        guard let cropped = image.cropping(to: crop),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
              )
        else { return nil }
        context.interpolationQuality = .high
        // Fill the thumbnail, cropping the overflow when the whole frame is shown.
        let fill = max(CGFloat(width) / crop.width, CGFloat(height) / crop.height)
        let drawSize = CGSize(width: crop.width * fill, height: crop.height * fill)
        let drawOrigin = CGPoint(x: (CGFloat(width) - drawSize.width) / 2, y: (CGFloat(height) - drawSize.height) / 2)
        context.draw(cropped, in: CGRect(origin: drawOrigin, size: drawSize))
        context.setStrokeColor(CGColor(srgbRed: 1, green: 0.84, blue: 0.3, alpha: 1))
        context.setLineWidth(1.5 * scale)
        for match in matches + [pictureBox].compactMap(\.self) {
            // Matches have a top-left origin; the bitmap context's origin is bottom-left.
            let rect = CGRect(
                x: drawOrigin.x + (match.minX * imageSize.width - crop.minX) * fill,
                y: drawOrigin.y + drawSize.height - (match.maxY * imageSize.height - crop.minY) * fill,
                width: match.width * imageSize.width * fill, height: match.height * imageSize.height * fill
            ).insetBy(dx: -3 * scale, dy: -2 * scale)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 3 * scale, cornerHeight: 3 * scale, transform: nil))
        }
        context.strokePath()
        return context.makeImage()
    }
}
