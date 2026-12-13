import AppKit
import ImageIO

/// The picture of what played, with rounded corners and the hairline edge that Music draws
/// around artwork, so that a light picture keeps its edge on a light plate; the app's icon
/// where the app gave no picture, or bytes that are no picture. The picture is made from the
/// app's bytes at the size it is shown, away from the main thread, and kept for the next
/// view of the same picture: a moment before or after shows the same item.
final class PlayPictureView: NSView {
    /// Only the thumbnails and the names of the pictures they came from. The library
    /// keeps the original bytes.
    static func makeCache() -> NSCache<NSString, CGImage> {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }

    /// The pixels of a picture's shorter side: twice its points, for a Retina display; a
    /// display of 1× draws it smaller.
    nonisolated static let pixelSide = Int(PlayView.artworkSide * 2)

    private let appIcon: NSImage
    private let onFallback: () -> Void

    init(
        name: String?, pictures: NSCache<NSString, CGImage>, artwork: @escaping (String) async -> Artwork?, appIcon: NSImage,
        onFallback: @escaping () -> Void
    ) {
        self.appIcon = appIcon
        self.onFallback = onFallback
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
        guard let name else {
            showIcon()
            return
        }
        if let picture = pictures.object(forKey: name as NSString) {
            show(picture)
            return
        }
        // Until the picture is made, its place holds just its edge. A view gone before
        // its turn needs neither the library read nor the thumbnail.
        showEdge()
        Task { [weak self] in
            guard self != nil else { return }
            guard let data = await artwork(name)?.data else {
                self?.showIcon()
                return
            }
            guard self != nil else { return }
            let picture = await Task.detached { Self.picture(from: data, side: Self.pixelSide) }.value
            guard let self else { return }
            guard let picture else { return self.showIcon() }
            pictures.setObject(picture, forKey: name as NSString, cost: picture.bytesPerRow * picture.height)
            self.show(picture)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A picture from an app's bytes whose shorter side has `side` pixels, so that it fills a
    /// square of that side without being enlarged; a smaller picture stays as it is. `nil`
    /// when the bytes are no picture the system can read.
    nonisolated static func picture(from data: Data, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double, let height = properties[kCGImagePropertyPixelHeight] as? Double,
              width > 0, height > 0 else { return nil }
        // The thumbnail's size is that of its longer side.
        let longerSide = (Double(side) * max(width, height) / min(width, height)).rounded(.up)
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longerSide, kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }

    private func showEdge() {
        layer?.cornerRadius = PlayView.artworkRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        needsDisplay = true
    }

    private func show(_ picture: CGImage) {
        showEdge()
        layer?.contents = picture
        // A picture that is not square fills the square from its middle.
        layer?.contentsGravity = .resizeAspectFill
    }

    /// An app's icon has its own shape and no edge.
    private func showIcon() {
        onFallback()
        layer?.borderWidth = 0
        layer?.masksToBounds = false
        let icon = NSImageView(image: appIcon)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        icon.frame = bounds
        icon.autoresizingMask = [.width, .height]
        addSubview(icon)
    }

    override var wantsUpdateLayer: Bool { true }

    // AppKit calls this under the view's appearance, so the colour is the one for it.
    override func updateLayer() {
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
}
