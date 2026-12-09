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
/// that was shown never leaves the Mac. There are two ways to ask, behind one `Fetch`:
/// `askSite` reads the page itself and is the one in use; `askSiteThroughLinkPresentation`
/// lets the system's LinkPresentation read it.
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

    /// - Parameter isOnline: Whether the Mac starts out online; then the system's network
    ///   path says. For tests.
    init(library: Library, isOnline: Bool? = nil, fetch: @escaping Fetch = SiteIcons.askSite) {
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

    // MARK: Asking a site itself

    /// Asks the site's front page for its icon, as a browser finds it: the icon the page
    /// names with `<link rel="icon">`, the largest it declares, or else `/favicon.ico`. Only
    /// the page's head is read. No cookies are sent or kept, nothing is cached, and nothing
    /// else the page names is loaded.
    nonisolated static func askSite(_ host: String) async throws -> Data? {
        guard let url = URL(string: "https://\(host)/") else { return nil }
        return try await askPage(at: url)
    }

    /// Reads the head of the page at `url` for the icon it names, and loads that icon.
    nonisolated static func askPage(at url: URL) async throws -> Data? {
        // Read up to the end of the head, or up to more than any head needs.
        let (head, response) = try await load(url, limit: maximumHead) { head in
            head.last == UInt8(ascii: ">") && String(decoding: head.suffix(7), as: UTF8.self).lowercased() == "</head>"
        }
        let page = response.url ?? url
        var candidates = isFound(response) ? Array(iconLinks(in: String(decoding: head, as: UTF8.self), page: page).prefix(1)) : []
        if let favicon = URL(string: "/favicon.ico", relativeTo: page)?.absoluteURL { candidates.append(favicon) }
        for candidate in candidates {
            let (data, response) = try await load(candidate, limit: maximumIcon)
            if isFound(response), data.count < maximumIcon, let icon = png(from: data, side: side) { return icon }
        }
        return nil
    }

    /// The first `limit` bytes at `url`, or fewer when `isEnough` says so.
    private nonisolated static func load(_ url: URL, limit: Int, isEnough: (Data) -> Bool = { _ in false }) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(from: url)
        defer { bytes.task.cancel() }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= limit || isEnough(data) { break }
        }
        return (data, response)
    }

    /// Whether the response is the thing asked for: a success, or not from a web server (an
    /// icon given in the page itself as a `data:` address).
    private nonisolated static func isFound(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? true
    }

    /// The icons a page names with `<link rel="icon">`, the largest first, as absolute
    /// addresses. An icon without declared sizes comes after those with them; a vector icon
    /// (SVG) is left out, as it cannot be drawn into the kept image.
    nonisolated static func iconLinks(in head: String, page: URL) -> [URL] {
        let base = tags("base", in: head).compactMap { $0["href"] }.first.flatMap { URL(string: $0, relativeTo: page)?.absoluteURL } ?? page
        let icons = tags("link", in: head).compactMap { attributes -> (url: URL, side: Int)? in
            guard let rel = attributes["rel"], rel.lowercased().split(whereSeparator: \.isWhitespace).contains("icon"),
                  let href = attributes["href"], let url = URL(string: href, relativeTo: base)?.absoluteURL,
                  ["http", "https", "data"].contains(url.scheme?.lowercased() ?? ""),
                  attributes["type"]?.lowercased() != "image/svg+xml", !url.path().lowercased().hasSuffix(".svg") else { return nil }
            // "16x16 32x32": the largest; "any" or nothing: unknown.
            let side = (attributes["sizes"] ?? "").lowercased().split(separator: " ")
                .compactMap { $0.split(separator: "x").first.flatMap { Int($0) } }.max() ?? 0
            return (url, side)
        }
        return icons.enumerated().sorted { ($0.element.side, -$0.offset) > ($1.element.side, -$1.offset) }.map(\.element.url)
    }

    /// The attributes of each `<name …>` tag in `html`, by lowercased name, with character
    /// references in their values decoded.
    private nonisolated static func tags(_ name: String, in html: String) -> [[String: String]] {
        let tag = try! Regex("<\(name)\\b([^>]*)>").ignoresCase()
        let attribute = try! Regex(#"([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#)
        return html.matches(of: tag).map { match in
            let text = match.output[1].substring.map(String.init) ?? ""
            var attributes: [String: String] = [:]
            for found in text.matches(of: attribute) {
                guard let key = found.output[1].substring else { continue }
                let value = (2...4).lazy.compactMap { found.output[$0].substring }.first.map(String.init) ?? ""
                attributes[key.lowercased()] = attributes[key.lowercased()] ?? decoded(value)
            }
            return attributes
        }
    }

    private nonisolated static func decoded(_ value: String) -> String {
        value.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// No cookies, no cache, no stored credentials: the site sees a request from no one in
    /// particular, and nothing it sends back is kept except the icon.
    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    /// The most of a page that is read for its head, and the largest icon file loaded.
    private static let maximumHead = 256 * 1024
    private static let maximumIcon = 1024 * 1024

    // MARK: Asking through LinkPresentation

    /// Asks the site's front page for its icon through LinkPresentation, which loads the
    /// page in WebKit and loads the icon the page names. The page itself is asked for
    /// without cookies; what WebKit loads after it sends the cookies the site set while the
    /// app runs.
    nonisolated static func askSiteThroughLinkPresentation(_ host: String) async throws -> Data? {
        guard let url = URL(string: "https://\(host)/") else { return nil }
        return try await askPageThroughLinkPresentation(at: url)
    }

    nonisolated static func askPageThroughLinkPresentation(at url: URL) async throws -> Data? {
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
