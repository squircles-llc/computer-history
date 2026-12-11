import AppKit

/// Whether a picture is light or dark where something is drawn over it, and so which
/// appearance, light with dark content or dark with light content, suits what is drawn
/// there. The system's glass and scroll edge effects measure the luminance behind them
/// in the same way; this does it for a picture the app has in hand.
///
/// A tone keeps its side while the brightness is middling, so it does not flicker when
/// the picture changes quickly, as it does while scrubbing.
nonisolated struct BackdropTone {
    /// The brightness above which a dark tone turns light, and below which a light one
    /// turns dark.
    private static let lightThreshold = 0.62
    private static let darkThreshold = 0.42

    private(set) var isLight = false

    var appearanceName: NSAppearance.Name { isLight ? .aqua : .darkAqua }

    /// Changes sides if the brightness behind, measured with `brightness(of:in:)`, is clearly the other one.
    mutating func adapt(toBrightness brightness: Double?) {
        guard let brightness else { return }
        if brightness > Self.lightThreshold {
            isLight = true
        } else if brightness < Self.darkThreshold {
            isLight = false
        }
    }

    /// The average brightness, from 0 to 1, of what is drawn behind a rectangle: a picture
    /// where the picture covers the rectangle and a plain ground where it does not, each
    /// counted by the area of the rectangle it fills. A picture is not always behind all
    /// that floats over it: one shown smaller than the screen ends before the screen does.
    /// - Parameters:
    ///   - frame: The rectangle, in the coordinates `pictureFrame` is in, origin at the bottom left.
    ///   - image: The picture, or `nil` where only the ground is drawn.
    ///   - pictureFrame: Where the whole picture is drawn.
    ///   - ground: The brightness of what is drawn around the picture.
    static func brightness(behind frame: CGRect, of image: CGImage?, drawnIn pictureFrame: CGRect, onGround ground: Double) -> Double? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        let covered = frame.intersection(pictureFrame)
        guard let image, !covered.isEmpty else { return ground }
        let region = CGRect(
            x: (covered.minX - pictureFrame.minX) / pictureFrame.width, y: (covered.minY - pictureFrame.minY) / pictureFrame.height,
            width: covered.width / pictureFrame.width, height: covered.height / pictureFrame.height
        )
        guard let pictureBrightness = brightness(of: image, in: region) else { return nil }
        let share = Double((covered.width * covered.height) / (frame.width * frame.height))
        return share * pictureBrightness + (1 - share) * ground
    }

    /// The average brightness, from 0 to 1, of a region of a picture.
    /// - Parameter region: In unit coordinates of the picture, origin at the bottom left.
    static func brightness(of image: CGImage, in region: CGRect) -> Double? {
        let unit = region.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let width = CGFloat(image.width), height = CGFloat(image.height)
        // A bitmap's rows count from the top.
        let pixels = CGRect(
            x: unit.minX * width, y: (1 - unit.maxY) * height, width: unit.width * width, height: unit.height * height
        ).integral
        guard !unit.isEmpty, let part = image.cropping(to: pixels),
              let context = CGContext(
                  data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        // Drawing the region into a single pixel averages it.
        context.interpolationQuality = .medium
        context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let pixel = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
    }
}
