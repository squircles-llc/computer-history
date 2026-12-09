import AppKit
import Network
import Synchronization
import Testing
@testable import App

/// The icons of web sites: asked once, kept in the library, never asked while offline, asked
/// again later when the site could not be reached; and what each way of asking asks a site for.
@Suite(.temporaryFolder) struct SiteIconsTests {
    private final class Calls: Sendable {
        let hosts = Mutex<[String]>([])
        let fails = Mutex(false)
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

    @Test func aSiteIsAskedOnceAndKept() async throws {
        let library = try makeLibrary()
        let calls = Calls()
        let icons = SiteIcons(library: library, isOnline: true) { host in
            calls.hosts.withLock { $0.append(host) }
            if calls.fails.withLock({ $0 }) { throw URLError(.cannotConnectToHost) }
            return host == "example.com" ? SiteIcons.png(from: Self.icon, side: SiteIcons.side) : nil
        }
        let first = await icons.icon(for: "example.com")
        #expect(first != nil)
        #expect(await icons.icon(for: "example.com") == first)
        // A site without an icon is kept as having none, and not asked again.
        #expect(await icons.icon(for: "plain.example") == nil)
        #expect(await icons.icon(for: "plain.example") == nil)
        #expect(calls.hosts.withLock { $0 } == ["example.com", "plain.example"])
        #expect(try await library.site(host: "example.com")?.icon == first)
        let kept = try #require(try await library.site(host: "plain.example"))
        #expect(kept.icon == nil)

        // A site that cannot be reached is not kept, and not asked again at once.
        calls.fails.withLock { $0 = true }
        #expect(await icons.icon(for: "down.example") == nil)
        #expect(await icons.icon(for: "down.example") == nil)
        #expect(calls.hosts.withLock { $0 }.filter { $0 == "down.example" }.count == 1)
        #expect(try await library.site(host: "down.example") == nil)
    }

    @Test func nothingIsAskedWhileOffline() async throws {
        let library = try makeLibrary()
        let calls = Calls()
        let icons = SiteIcons(library: library, isOnline: false) { host in
            calls.hosts.withLock { $0.append(host) }
            return nil
        }
        #expect(await icons.icon(for: "example.com") == nil)
        #expect(calls.hosts.withLock { $0 }.isEmpty)
        #expect(try await library.site(host: "example.com") == nil)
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

    @Test func theIconsAPageNames() {
        let page = URL(string: "https://example.com/a/")!
        let head = """
            <head><base href="/static/">
            <LINK REL="shortcut icon" href="small.ico">
            <link rel=icon sizes="16x16 32x32" href='mid.png'>
            <link rel="icon" type="image/svg+xml" href="vector.svg">
            <link rel="apple-touch-icon" sizes="180x180" href="touch.png">
            <link rel="icon" sizes="96x96" href="https://cdn.example.net/big.png?a=1&amp;b=2">
            <link rel="stylesheet" href="style.css">
            </head>
            """
        #expect(SiteIcons.iconLinks(in: head, page: page).map(\.absoluteString) == [
            "https://cdn.example.net/big.png?a=1&b=2",
            "https://example.com/static/mid.png",
            "https://example.com/static/small.ico",
        ])
    }

    /// What is asked of a site, seen by a server on this Mac: the page, read up to the end
    /// of its head, and the icon it names. Nothing else the page names is loaded, and what
    /// the site sets is never sent back.
    @Test func whatTheSiteIsAskedFor() async throws {
        let server = try PageServer()
        defer { server.stop() }
        let port = try await server.start()
        let data = try await SiteIcons.askPage(at: URL(string: "http://localhost:\(port)/")!)
        _ = try await SiteIcons.askPage(at: URL(string: "http://localhost:\(port)/")!)
        let requests = server.requests.withLock { $0 }
        for request in requests { print("Request:\n\(request)") }
        #expect(requests.map { $0.split(separator: " ").prefix(2).joined(separator: " ") } == ["GET /", "GET /icon.png", "GET /", "GET /icon.png"])
        #expect(!requests.contains { $0.lowercased().contains("\ncookie:") })
        #expect(data != nil)
    }

    /// A page that names no icon, or cannot be read, leaves `/favicon.ico`.
    @Test func withoutALinkTheSiteIconIsAsked() async throws {
        let server = try PageServer(page: "<html><head><title>Plain</title></head><body></body></html>")
        defer { server.stop() }
        let port = try await server.start()
        #expect(try await SiteIcons.askPage(at: URL(string: "http://localhost:\(port)/")!) != nil)
        #expect(try await SiteIcons.askPage(at: URL(string: "http://localhost:\(port)/missing")!) != nil)
        let requests = server.requests.withLock { $0 }.map { $0.split(separator: " ").prefix(2).joined(separator: " ") }
        #expect(requests == ["GET /", "GET /favicon.ico", "GET /missing", "GET /favicon.ico"])
    }

    /// What LinkPresentation asks a site for, printed for the record of what leaves the Mac.
    /// It loads the page in WebKit, which also asks for the touch icons, the preview image and
    /// the favicon, and sends back what the site set.
    @Test func whatLinkPresentationAsksFor() async throws {
        let server = try PageServer()
        defer { server.stop() }
        let port = try await server.start()
        let data = try await SiteIcons.askPageThroughLinkPresentation(at: URL(string: "http://localhost:\(port)/")!)
        let requests = server.requests.withLock { $0 }
        for request in requests { print("Request:\n\(request)") }
        #expect(requests.contains { $0.hasPrefix("GET / ") })
        #expect(requests.first { $0.hasPrefix("GET / ") }.map { !$0.lowercased().contains("\ncookie:") } == true)
        #expect(data != nil)
    }
}

/// A web server on this Mac with one page, by default one that names an icon and a preview
/// image and sets a cookie, for seeing what is asked of a site. `/missing` is not found;
/// any other address is the page, and `.png` and `.ico` addresses are an icon.
private final class PageServer: Sendable {
    let requests = Mutex<[String]>([])
    private let page: String
    private let listener: NWListener
    private let queue = DispatchQueue(label: "PageServer")

    init(page: String = """
        <html><head><title>Test</title>
        <link rel="icon" href="/icon.png">
        <meta property="og:image" content="/preview.png">
        <script>fetch("/script-ran")</script>
        </head><body>Test<img src="/body.png"></body></html>
        """) throws {
        self.page = page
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
            let (status, type, body): (String, String, Data) = switch path {
            case "/missing": ("404 Not Found", "text/html", Data("Not found".utf8))
            case _ where isIcon: ("200 OK", "image/png", Self.iconData)
            default: ("200 OK", "text/html", Data(page.utf8))
            }
            let cookie = isIcon ? "" : "Set-Cookie: test=1; Path=/\r\n"
            let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(cookie)Connection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static let iconData: Data = {
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    }()
}
