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

    /// Measures the picture in `region` and changes sides if it is clearly the other one.
    /// - Parameter region: In unit coordinates of the picture, origin at the bottom left.
    mutating func adapt(to image: CGImage, in region: CGRect) {
        guard let brightness = Self.brightness(of: image, in: region) else { return }
        if brightness > Self.lightThreshold {
            isLight = true
        } else if brightness < Self.darkThreshold {
            isLight = false
        }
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
