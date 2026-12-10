import AppKit
import LinkPresentation
import Network
import UniformTypeIdentifiers
import os

/// The icons of the web sites seen in windows. A site is asked for its icon once, the first
/// time the interface shows it, and what it gives is kept in the library as part of the site
/// (`SiteRecord`). Nothing is asked while the Mac is offline, and a site that could not be
/// reached is asked again later.
///
/// Only the site's own front page is asked for, at `https://<host>/`: the address of the page
/// that was shown never leaves the Mac. LinkPresentation loads it in WebKit, which also
/// loads what the page names for a preview: its icon, the touch icons, the preview image
/// and `/favicon.ico`. The page itself is asked for without cookies; what WebKit loads after
/// it sends the cookies the site set, which WebKit keeps in memory while the app runs.
actor SiteIcons {
    /// Asks a site for its icon: PNG data, or `nil` when the site has none. Throws when
    /// the site could not be asked.
    typealias Fetch = @Sendable (_ host: String) async throws -> Data?

    private let library: Library
    private let fetch: Fetch
    private let network = NWPathMonitor()
    private var isOnline: Bool
    /// The hosts being asked now.
    private var asking: Set<String> = []
    /// When each host that could not be reached was last tried, so that it is not tried
    /// over and over.
    private var failures: [String: Date] = [:]
    private static let retryInterval: TimeInterval = 60 * 60
    /// The side of the kept icon, in pixels: a 16-point icon at twice the resolution, with room.
    static let side = 64
    private nonisolated static let logger = Logger(subsystem: "Activity", category: "SiteIcons")

    /// - Parameters:
    ///   - isOnline: Whether the Mac is online. When `nil`, the system's network path says.
    ///   - fetch: Asks a site for its icon.
    init(library: Library, isOnline: Bool?, fetch: @escaping Fetch) {
        self.library = library
        self.fetch = fetch
        self.isOnline = isOnline ?? true
        if isOnline == nil {
            network.pathUpdateHandler = { [weak self] path in
                let isOnline = path.status == .satisfied
                Task { await self?.setOnline(isOnline) }
            }
            network.start(queue: DispatchQueue(label: "SiteIcons.network", qos: .utility))
        }
    }

    deinit { network.cancel() }

    private func setOnline(_ isOnline: Bool) {
        self.isOnline = isOnline
        if isOnline { failures.removeAll() }
    }

    /// The icon of the site at `host`, asking the site when it was never asked. `nil` when
    /// the site has none, cannot be asked now, or while it is being asked elsewhere.
    func icon(for host: String) async -> Data? {
        if let site = try? await library.site(host: host) { return site.icon }
        guard isOnline, !asking.contains(host),
              failures[host].map({ Date().timeIntervalSince($0) > Self.retryInterval }) ?? true else { return nil }
        asking.insert(host)
        defer { asking.remove(host) }
        do {
            let icon = try await fetch(host)
            try await library.save(SiteRecord(host: host, icon: icon, checkedDate: Date()))
            failures[host] = nil
            return icon
        } catch {
            failures[host] = Date()
            Self.logger.info("The site \(host, privacy: .private) could not be asked for its icon: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Asks the site's front page for its icon through LinkPresentation, which loads the
    /// page in WebKit and loads the icon the page names.
    nonisolated static func askSite(_ host: String) async throws -> Data? {
        guard let url = URL(string: "https://\(host)/") else { return nil }
        return try await askPage(at: url)
    }

    nonisolated static func askPage(at url: URL) async throws -> Data? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        let provider = LPMetadataProvider()
        provider.timeout = 20
        let metadata = try await provider.startFetchingMetadata(for: request)
        guard let iconProvider = metadata.iconProvider else { return nil }
        let data: Data? = try await withCheckedThrowingContinuation { continuation in
            _ = iconProvider.loadDataRepresentation(for: .image) { data, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data) }
            }
        }
        return data.flatMap { png(from: $0, side: side) }
    }

    // MARK: The kept image

    /// The image in `data` drawn at `side` pixels square, as PNG.
    nonisolated static func png(from data: Data, side: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        // The largest of the sizes the file holds (an .ico holds several).
        let index = (0..<CGImageSourceGetCount(source)).max { a, b in
            func width(_ index: Int) -> Int {
                (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int ?? 0
            }
            return width(a) < width(b)
        } ?? 0
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil),
              let context = CGContext(
                  data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        let scale = min(CGFloat(side) / CGFloat(image.width), CGFloat(side) / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.draw(image, in: CGRect(x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2, width: size.width, height: size.height))
        guard let result = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, result, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
