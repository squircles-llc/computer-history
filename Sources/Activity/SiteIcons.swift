import AppKit
import LinkPresentation
import UniformTypeIdentifiers
import os

/// The icons of the web sites seen in windows. A site is asked for its icon once, the first
/// time the interface shows it, and what it gives is kept in the library as part of the site
/// (`SiteRecord`). Nothing is asked over a network in Low Data Mode, cellular or a hotspot, as
/// for Apple's lookup of apps (`AppStoreLookup`), nor while the Mac is offline; a site that
/// could not be reached is asked again later.
///
/// A site is asked on behalf of the app whose window showed it, and never for an app the user
/// excluded. The one who asks says whether that app is still allowed (`Allowed`), and the
/// answer is read again at each step that reaches the site or the library: before the page is
/// asked for, before its icon is loaded, and where the answer is kept. What a site gave to a
/// request whose app was excluded meanwhile is neither kept nor returned, and its failure does
/// not put off a later request for another app.
///
/// Only the site's own front page is asked for, at `https://<host>/`: the address of the page
/// that was shown never leaves the Mac. LinkPresentation loads it in WebKit, which also
/// loads what the page names for a preview: its icon, the touch icons, the preview image
/// and `/favicon.ico`. The page itself is asked for without cookies; what WebKit loads after
/// it sends the cookies the site set, which WebKit keeps in memory while the app runs.
actor SiteIcons {
    /// Asks a site for its icon: PNG data, or `nil` when the site has none. Throws when
    /// the site could not be asked, and `Withdrawn` when the app was excluded first.
    typealias Fetch = @Sendable (_ host: String, _ allowed: @escaping Allowed) async throws -> Data?
    /// Whether the app a site is asked for is not excluded now.
    typealias Allowed = @Sendable () -> Bool

    /// The app a site was being asked for was excluded before the site gave its answer.
    struct Withdrawn: Error {}

    private let library: Library
    private let fetch: Fetch
    /// The state of the network, once it is known. WebKit takes no limit on the networks it
    /// loads over, so the limit is kept here, before a site is asked.
    private var network: NetworkState?
    /// Those waiting for the network's state to be known.
    private var networkWaiters: [CheckedContinuation<Void, Never>] = []
    private let networkStates: @Sendable () -> AsyncStream<NetworkState>
    /// Follows the network's state from the first time a site is to be asked.
    private var networkObservation: Task<Void, Never>?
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
    ///   - networkStates: The state of the network now and at every change.
    ///   - fetch: Asks a site for its icon.
    init(library: Library, networkStates: @escaping @Sendable () -> AsyncStream<NetworkState>, fetch: @escaping Fetch) {
        self.library = library
        self.fetch = fetch
        self.networkStates = networkStates
    }

    deinit { networkObservation?.cancel() }

    private func setNetwork(_ state: NetworkState) {
        if state == .unlimited, network != .unlimited { failures.removeAll() }
        network = state
        let waiters = networkWaiters
        networkWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// The icon of the site at `host`, asking the site when it was never asked. `nil` when
    /// the site has none, cannot be asked now, or while it is being asked elsewhere, and when
    /// the app it is asked for is excluded before the answer is kept.
    func icon(for host: String, allowed: @escaping Allowed) async -> Data? {
        if let site = try? await library.site(host: host) { return site.icon }
        if networkObservation == nil {
            networkObservation = Task { [weak self, networkStates] in
                for await state in networkStates() {
                    await self?.setNetwork(state)
                }
                // A stream that ends says nothing more of the network, which is then taken as none.
                await self?.setNetwork(.none)
            }
        }
        if network == nil { await withCheckedContinuation { networkWaiters.append($0) } }
        // The waits above can outlast an exclusion, so the app is looked at after them.
        guard network == .unlimited, !asking.contains(host),
              failures[host].map({ Date().timeIntervalSince($0) > Self.retryInterval }) ?? true, allowed() else { return nil }
        asking.insert(host)
        defer { asking.remove(host) }
        do {
            let icon = try await fetch(host, allowed)
            guard try await library.save(SiteRecord(host: host, icon: icon, checkedDate: Date()), if: allowed) else { return nil }
            failures[host] = nil
            return icon
        } catch {
            // The site did not fail the app that may ask for it next.
            guard !(error is Withdrawn), allowed() else { return nil }
            failures[host] = Date()
            Self.logger.info("The site \(host, privacy: .private) could not be asked for its icon: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Asks the site's front page for its icon through LinkPresentation, which loads the
    /// page in WebKit and loads the icon the page names.
    nonisolated static func askSite(_ host: String, allowed: @escaping Allowed) async throws -> Data? {
        guard let url = URL(string: "https://\(host)/") else { return nil }
        return try await askPage(at: url, allowed: allowed)
    }

    /// Each load starts in the same stretch of code that reads `allowed`, with no wait between.
    nonisolated static func askPage(at url: URL, allowed: Allowed) async throws -> Data? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        let provider = LPMetadataProvider()
        provider.timeout = 20
        guard allowed() else { throw Withdrawn() }
        let metadata = try await provider.startFetchingMetadata(for: request)
        guard let iconProvider = metadata.iconProvider else { return nil }
        guard allowed() else { throw Withdrawn() }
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
