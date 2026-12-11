import AppKit

/// One cell of the search results grid: a thumbnail, the app, and when it was seen.
final class SearchResultItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SearchResultItem")
    static let size = NSSize(width: SearchThumbnail.pointSize.width, height: SearchThumbnail.pointSize.height + 34)

    private let thumbnailView = NSImageView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    private var thumbnailTask: Task<Void, Never>?

    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: Self.size))
        thumbnailView.imageScaling = .scaleAxesIndependently
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 8
        thumbnailView.layer?.cornerCurve = .continuous
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.layer?.borderWidth = 1
        thumbnailView.layer?.borderColor = NSColor.separatorColor.cgColor
        thumbnailView.layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.25).cgColor
        thumbnailView.frame = NSRect(x: 0, y: 34, width: Self.size.width, height: SearchThumbnail.pointSize.height)
        iconView.frame = NSRect(x: 0, y: 6, width: 20, height: 20)
        nameLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.frame = NSRect(x: 26, y: 14, width: Self.size.width - 26, height: 14)
        dateLabel.font = .systemFont(ofSize: 9)
        dateLabel.textColor = .secondaryLabelColor
        dateLabel.frame = NSRect(x: 26, y: 2, width: Self.size.width - 26, height: 12)
        for subview in [thumbnailView, iconView, nameLabel, dateLabel] { view.addSubview(subview) }
    }

    func configure(with result: SearchResult, imageProvider: FrameImageProvider) {
        iconView.image = AppCatalog.shared.icon(for: result.frame.bundleID)
        nameLabel.stringValue = result.frame.appName
        dateLabel.stringValue = MomentFormatter().string(for: result.date)
        thumbnailView.image = nil
        thumbnailTask?.cancel()
        let scale = view.window?.backingScaleFactor ?? 2
        thumbnailTask = Task { [weak self] in
            guard let image = try? await imageProvider.image(for: result.frame), !Task.isCancelled,
                  let thumbnail = await SearchThumbnail.render(
                      frame: image, matches: result.matches, pictureBox: result.pictureBox, scale: scale
                  ),
                  !Task.isCancelled else { return }
            self?.thumbnailView.image = NSImage(cgImage: thumbnail, size: SearchThumbnail.pointSize)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailTask?.cancel()
    }
}
