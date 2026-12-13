import Foundation
import Synchronization
import Testing
@testable import App

@Suite(.temporaryFolder) struct AppStoreLookupTests {
    private static let asked = Date(timeIntervalSince1970: 2_000_000_000)

    /// What the lookup answers about the apps in `listed`, in the shape Apple gives.
    static func answer(_ listed: [(bundleID: String, name: String, artwork: String)], server: TestHTTPServer) -> Data {
        let results: [[String: Any]] = listed.enumerated().map { index, app in
            [
                "kind": "software", "bundleId": app.bundleID, "trackId": 1000 + index, "trackName": app.name,
                "sellerName": "\(app.name) Inc.", "artworkUrl512": server.baseURL.appending(path: app.artwork).absoluteString,
            ]
        }
        return try! JSONSerialization.data(withJSONObject: ["resultCount": results.count, "results": results])
    }

    static func service(
        _ server: TestHTTPServer, now: @escaping @Sendable () -> Date = { asked }, pause: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) -> AppStoreLookup.Service {
        AppStoreLookup.Service(
            endpoint: server.baseURL.appending(path: "lookup"), storefront: "us",
            session: URLSession(configuration: AppStoreLookup.Service.sessionConfiguration),
            pause: pause, now: now
        )
    }

    private func makeLibrary() throws -> Library {
        try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
    }

    /// Many apps are asked about in one request; each app the lookup lists is kept with its
    /// artwork, one it does not list is kept as unknown, and the answer holds for the
    /// response's `max-age` less its `Age`.
    @Test(.timeLimit(.minutes(1))) func appsAreAskedAboutTogetherAndTheAnswerKept() async throws {
        let server = try await TestHTTPServer()
        defer { server.stop() }
        server.setFile(
            Self.answer([("com.example.One", "One", "art/one.jpg")], server: server), at: "lookup",
            headers: ["Cache-Control": "max-age=86400", "Age": "400"]
        )
        server.setFile(Data("artwork".utf8), at: "art/one.jpg")
        let library = try makeLibrary()
        for (index, id) in ["com.example.One", "com.example.gone"].enumerated() {
            try await library.insert(frontWindow(
                id: Int64(index + 1), bundleID: id, appName: "Example", windowTitle: nil, url: nil, displayID: 1,
                startDate: Date(timeIntervalSince1970: 1), endDate: Date(timeIntervalSince1970: 2)
            ))
        }
        let lookup = AppStoreLookup(library: library, service: Self.service(server))

        let records = try #require(await lookup.ask(about: ["com.example.one", "com.example.gone"], known: [:]) as [StoreApplicationRecord]?)

        #expect(server.requests.map(\.path) == ["lookup?bundleId=com.example.gone,com.example.one&country=us", "art/one.jpg"])
        let expiry = Self.asked.addingTimeInterval(86000)
        let one = StoreApplicationRecord(
            bundleID: "com.example.one", storefront: "us", askedDate: Self.asked, expiryDate: expiry,
            listing: .init(storeID: 1000, name: "One", seller: "One Inc.", artworkURL: server.baseURL.appending(path: "art/one.jpg"), artwork: Data("artwork".utf8))
        )
        let gone = StoreApplicationRecord(bundleID: "com.example.gone", storefront: "us", askedDate: Self.asked, expiryDate: expiry, listing: nil)
        #expect(Set(records.map(\.bundleID)) == ["com.example.one", "com.example.gone"])
        #expect(try await library.storeApplications() == ["com.example.one": one, "com.example.gone": gone])

        // Asked again, the artwork is not read again while its address is the same.
        _ = await lookup.ask(about: ["com.example.one"], known: try await library.storeApplications())
        #expect(server.requests.filter { $0.path == "art/one.jpg" }.count == 1)
        try await library.deleteAll().requireComplete()
        try await library.save(records)
        #expect(try await library.storeApplications().isEmpty)
    }

    @Test func anEmptyStoreNameIsNoListing() async throws {
        let server = try await TestHTTPServer()
        defer { server.stop() }
        server.setFile(Self.answer([("com.example.blank", "", "art/blank.jpg")], server: server), at: "lookup")
        let library = try makeLibrary()
        let lookup = AppStoreLookup(library: library, service: Self.service(server))
        let records = await lookup.ask(about: ["com.example.blank"], known: [:])
        #expect(records.count == 1 && records.first?.listing == nil)
        #expect(server.requests.count == 1)
    }

    /// More apps than one request takes go in several, `interval` apart.
    @Test(.timeLimit(.minutes(1))) func requestsAreKeptApart() async throws {
        let server = try await TestHTTPServer()
        defer { server.stop() }
        server.setFile(Self.answer([], server: server), at: "lookup", headers: ["Cache-Control": "max-age=60"])
        let pauses = Pauses()
        let lookup = AppStoreLookup(library: try makeLibrary(), service: Self.service(server, pause: { duration in pauses.durations.withLock { $0.append(duration) } }))

        let records = await lookup.ask(about: (0..<120).map { "com.example.app\($0)" }, known: [:])

        #expect(records.count == 120 && records.allSatisfy { $0.listing == nil })
        #expect(server.requests.count == 3)
        // Each later request waits for its turn, `interval` after the one before; the first
        // waits for none. The test's clock stands still, so the turns add up.
        #expect(pauses.durations.withLock { $0 } == [AppStoreLookup.interval, AppStoreLookup.interval * 2])
    }

    /// An app the lookup could not be asked about is not asked about again for an hour.
    @Test(.timeLimit(.minutes(1))) func aFailedRequestWaitsAnHour() async throws {
        let server = try await TestHTTPServer()
        defer { server.stop() }
        server.setFile(Self.answer([], server: server), at: "lookup")
        server.addFaults([.status(503)], at: "lookup?bundleId=com.example.one&country=us")
        let now = Mutex(Self.asked)
        let library = try makeLibrary()
        let lookup = AppStoreLookup(library: library, service: Self.service(server, now: { now.withLock { $0 } }))

        #expect(await lookup.ask(about: ["com.example.one"], known: [:]).isEmpty)
        #expect(try await library.storeApplications().isEmpty)
        #expect(await lookup.ask(about: ["com.example.one"], known: [:]).isEmpty)
        #expect(server.requests.count == 1)

        now.withLock { $0 = Self.asked.addingTimeInterval(AppStoreLookup.retryInterval + 1) }
        #expect(await lookup.ask(about: ["com.example.one"], known: [:]).count == 1)
        #expect(server.requests.count == 2)
    }

    private final class Pauses: Sendable {
        let durations = Mutex<[Duration]>([])
    }

    @Test func freshnessFollowsCacheControl() throws {
        func response(_ headers: [String: String]) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 200, httpVersion: nil, headerFields: headers))
        }
        #expect(AppStoreLookup.freshness(of: try response(["Cache-Control": "max-age=86400"])) == 86400)
        #expect(AppStoreLookup.freshness(of: try response(["Cache-Control": "public, Max-Age=600", "Age": "100"])) == 500)
        #expect(AppStoreLookup.freshness(of: try response(["Cache-Control": "max-age=60", "Age": "100"])) == 0)
        #expect(AppStoreLookup.freshness(of: try response([:])) == 0)
    }
}
