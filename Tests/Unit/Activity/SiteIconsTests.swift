import AppKit
import Network
import Synchronization
import Testing
@testable import App

/// The icons of web sites: asked once, kept in the library, never asked while offline or over
/// a network the user limits, asked again later when the site could not be reached; and what
/// is asked of a site.
@Suite(.temporaryFolder) struct SiteIconsTests {
    private final class Calls: Sendable {
        let hosts = Mutex<[String]>([])
        let fails = Mutex(false)
    }

    private static func network(_ state: NetworkState) -> @Sendable () -> AsyncStream<NetworkState> {
        { AsyncStream { $0.yield(state) } }
    }

    private func makeLibrary() throws -> Library {
        try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
    }

    private static let icon: Data = {
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.systemOrange.setFill()
            rect.fill()
            return true
        }
        let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
        return bitmap.representation(using: .png, properties: [:])!
    }()

    @Test(.timeLimit(.minutes(1))) func aSiteIsAskedOnceAndKept() async throws {
        let library = try makeLibrary()
        for (index, host) in ["example.com", "plain.example"].enumerated() {
            try await library.insert(frontWindow(
                id: Int64(index + 1), bundleID: "browser", appName: "Browser", windowTitle: nil, url: "https://\(host)/", displayID: 1,
                startDate: Date(timeIntervalSince1970: 10), endDate: Date(timeIntervalSince1970: 20)
            ))
        }
        let calls = Calls()
        let icons = SiteIcons(library: library, networkStates: Self.network(.unlimited)) { host, _ in
            calls.hosts.withLock { $0.append(host) }
            if calls.fails.withLock({ $0 }) { throw URLError(.cannotConnectToHost) }
            return host == "example.com" ? SiteIcons.png(from: Self.icon, side: SiteIcons.side) : nil
        }
        let first = await icons.icon(for: "example.com", allowed: { true })
        #expect(first != nil)
        #expect(await icons.icon(for: "example.com", allowed: { true }) == first)
        // A site without an icon is kept as having none, and not asked again.
        #expect(await icons.icon(for: "plain.example", allowed: { true }) == nil)
        #expect(await icons.icon(for: "plain.example", allowed: { true }) == nil)
        #expect(calls.hosts.withLock { $0 } == ["example.com", "plain.example"])
        #expect(try await library.site(host: "example.com")?.icon == first)
        let kept = try #require(try await library.site(host: "plain.example"))
        #expect(kept.icon == nil)

        // A site that cannot be reached is not kept, and not asked again at once.
        calls.fails.withLock { $0 = true }
        #expect(await icons.icon(for: "down.example", allowed: { true }) == nil)
        #expect(await icons.icon(for: "down.example", allowed: { true }) == nil)
        #expect(calls.hosts.withLock { $0 }.filter { $0 == "down.example" }.count == 1)
        #expect(try await library.site(host: "down.example") == nil)
        try await library.deleteAll().requireComplete()
        try await library.save(kept)
        #expect(try await library.site(host: kept.host) == nil)
    }

    /// Offline, in Low Data Mode, on cellular or on a hotspot, no site is asked: WebKit, which
    /// loads the page, takes no such limit of its own.
    @Test(.timeLimit(.minutes(1)), arguments: [NetworkState.none, .constrained, .expensive])
    func nothingIsAskedOverANetworkThatIsOfflineOrLimited(network: NetworkState) async throws {
        let library = try makeLibrary()
        let calls = Calls()
        let icons = SiteIcons(library: library, networkStates: Self.network(network)) { host, _ in
            calls.hosts.withLock { $0.append(host) }
            return nil
        }
        #expect(await icons.icon(for: "example.com", allowed: { true }) == nil)
        #expect(calls.hosts.withLock { $0 }.isEmpty)
        #expect(try await library.site(host: "example.com") == nil)
    }

    private func makeLibrary(showing hosts: [String]) async throws -> Library {
        let library = try makeLibrary()
        for (index, host) in hosts.enumerated() {
            try await library.insert(frontWindow(
                id: Int64(index + 1), bundleID: "browser", appName: "Browser", windowTitle: nil, url: "https://\(host)/", displayID: 1,
                startDate: Date(timeIntervalSince1970: 10), endDate: Date(timeIntervalSince1970: 20)
            ))
        }
        return library
    }

    /// An app excluded while the request waits for the network's state is not asked for.
    @Test(.timeLimit(.minutes(1))) func noSiteIsAskedForAnAppExcludedWhileTheRequestWaits() async throws {
        let library = try await makeLibrary(showing: ["example.com"])
        let calls = Calls()
        let allowed = Mutex(true)
        let (states, network) = AsyncStream.makeStream(of: NetworkState.self)
        let icons = SiteIcons(library: library, networkStates: { states }) { host, _ in
            calls.hosts.withLock { $0.append(host) }
            return SiteIcons.png(from: Self.icon, side: SiteIcons.side)
        }
        async let waiting = icons.icon(for: "example.com", allowed: { allowed.withLock { $0 } })
        // The request reads `allowed` only after the network's state arrives.
        allowed.withLock { $0 = false }
        network.yield(.unlimited)
        #expect(await waiting == nil)
        #expect(calls.hosts.withLock { $0 }.isEmpty)
        #expect(try await library.site(host: "example.com") == nil)
        // Another app that shows the same site is asked for at once.
        #expect(await icons.icon(for: "example.com", allowed: { true }) != nil)
        #expect(calls.hosts.withLock { $0 } == ["example.com"])
    }

    /// What a site gives after its app was excluded is not kept, not returned, and does not
    /// put off a request for another app, whether the site answered or failed.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func anAnswerForAnAppExcludedMeanwhileIsDropped(fails: Bool) async throws {
        let library = try await makeLibrary(showing: ["example.com"])
        let calls = Calls()
        let allowed = Mutex(true)
        let icons = SiteIcons(library: library, networkStates: Self.network(.unlimited)) { host, _ in
            let first = calls.hosts.withLock { $0.append(host); return $0.count == 1 }
            if first {
                allowed.withLock { $0 = false }
                if fails { throw URLError(.cannotConnectToHost) }
            }
            return SiteIcons.png(from: Self.icon, side: SiteIcons.side)
        }
        #expect(await icons.icon(for: "example.com", allowed: { allowed.withLock { $0 } }) == nil)
        #expect(try await library.site(host: "example.com") == nil)
        let other = await icons.icon(for: "example.com", allowed: { true })
        #expect(other != nil)
        #expect(calls.hosts.withLock { $0 }.count == 2)
        #expect(try await library.site(host: "example.com")?.icon == other)
    }

    /// A request withdrawn before its page is asked for is not a failure of the site.
    @Test(.timeLimit(.minutes(1))) func aWithdrawnRequestDoesNotPutOffTheNext() async throws {
        let library = try await makeLibrary(showing: ["example.com"])
        let calls = Calls()
        let icons = SiteIcons(library: library, networkStates: Self.network(.unlimited)) { host, allowed in
            calls.hosts.withLock { $0.append(host) }
            guard allowed() else { throw SiteIcons.Withdrawn() }
            return SiteIcons.png(from: Self.icon, side: SiteIcons.side)
        }
        let first = Mutex(true)
        // Allowed when the request is taken up, excluded when the page would be asked for.
        #expect(await icons.icon(for: "example.com", allowed: { first.withLock { defer { $0 = false }; return $0 } }) == nil)
        #expect(await icons.icon(for: "example.com", allowed: { true }) != nil)
        #expect(calls.hosts.withLock { $0 }.count == 2)
    }

    /// The page is not asked for when the app is excluded as the load would start.
    @Test func noPageIsLoadedForAnExcludedApp() async throws {
        await #expect(throws: SiteIcons.Withdrawn.self) {
            try await SiteIcons.askPage(at: URL(string: "https://example.invalid/")!, allowed: { false })
        }
    }

    @Test func theLibraryKeepsNoAnswerForAnExcludedApp() async throws {
        let library = try await makeLibrary(showing: ["example.com"])
        let site = SiteRecord(host: "example.com", icon: nil, checkedDate: Date(timeIntervalSince1970: 30))
        #expect(try await library.save(site, if: { false }) == false)
        #expect(try await library.site(host: "example.com") == nil)
        #expect(try await library.save(site, if: { true }))
        #expect(try await library.site(host: "example.com") != nil)
    }

    @Test func theHostOfAnAddress() {
        #expect(SiteRecord.host(of: "https://WWW.Example.com/a/b?c=d") == "www.example.com")
        #expect(SiteRecord.host(of: "http://localhost:8080/") == "localhost")
        #expect(SiteRecord.host(of: "file:///Users/me/a.html") == nil)
        #expect(SiteRecord.host(of: "about:blank") == nil)
    }

    @Test func anIconIsKeptAtOneSize() throws {
        let png = try #require(SiteIcons.png(from: Self.icon, side: SiteIcons.side))
        let image = try #require(NSBitmapImageRep(data: png))
        #expect(image.pixelsWide == SiteIcons.side && image.pixelsHigh == SiteIcons.side)
    }

    /// What is asked of a site, seen by a server on this Mac, printed for the record of what
    /// leaves the Mac. LinkPresentation loads the page in WebKit, which also asks for the
    /// touch icons, the preview image and the favicon, and sends back what the site set.
    @Test(.timeLimit(.minutes(1)), .liveSystem) func whatTheSiteIsAskedFor() async throws {
        let server = try PageServer()
        defer { server.stop() }
        let port = try await server.start()
        let data = try await SiteIcons.askPage(at: URL(string: "http://localhost:\(port)/")!, allowed: { true })
        let requests = server.requests.withLock { $0 }
        for request in requests { print("Request:\n\(request)") }
        #expect(requests.contains { $0.hasPrefix("GET / ") })
        #expect(requests.contains { $0.hasPrefix("GET /icon.png ") })
        // The page itself is asked for without cookies.
        #expect(requests.first { $0.hasPrefix("GET / ") }.map { !$0.lowercased().contains("\ncookie:") } == true)
        #expect(data != nil)
    }
}

/// A web server on this Mac with one page that names an icon and a preview image and sets a
/// cookie, for seeing what is asked of a site. Addresses ending in `.png` or `.ico` are an
/// icon; any other address is the page.
private final class PageServer: Sendable {
    let requests = Mutex<[String]>([])
    private let listener: NWListener
    private let queue = DispatchQueue(label: "PageServer")

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            receive(on: connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if !resumed.withLock({ let was = $0; $0 = true; return was }) { continuation.resume(returning: listener.port!.rawValue) }
                case .failed(let error):
                    if !resumed.withLock({ let was = $0; $0 = true; return was }) { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, isComplete, _ in
            guard let data, let text = String(data: data, encoding: .utf8) else {
                if !isComplete { receive(on: connection) }
                return
            }
            requests.withLock { $0.append(text) }
            let path = text.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let isIcon = path.hasSuffix(".png") || path.hasSuffix(".ico")
            let (type, body) = isIcon ? ("image/png", Self.iconData) : ("text/html", Self.page)
            let cookie = isIcon ? "" : "Set-Cookie: test=1; Path=/\r\n"
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(cookie)Connection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static let page = Data("""
        <html><head><title>Test</title>
        <link rel="icon" href="/icon.png">
        <meta property="og:image" content="/preview.png">
        <script>fetch("/script-ran")</script>
        </head><body>Test<img src="/body.png"></body></html>
        """.utf8)

    private static let iconData: Data = {
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    }()
}
