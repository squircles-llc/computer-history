import Foundation
import OSLog

/// Asks Apple's lookup of the App Store for the names and artwork of apps, by bundle
/// identifier, and keeps what it says in the library (`StoreApplicationRecord`), the
/// artwork as Apple gave it.
///
/// Many apps are asked in one request, and requests are at least `interval` apart: Apple
/// says its lookup takes about 20 requests a minute. An answer holds for as long as the
/// response's `Cache-Control` says (RFC 9111, 4.2: its `max-age` less its `Age`); the app
/// keeps showing it after that while it asks again. An app the lookup could not be asked
/// about is asked again an hour later at the earliest. Nothing is asked over a network in Low
/// Data Mode, cellular or a hotspot, as for downloads of models the user did not allow there.
actor AppStoreLookup {
    /// Where and how the lookup is asked.
    struct Service: Sendable {
        /// The lookup's address, without a query.
        var endpoint: URL
        /// The two-letter country code of the store asked; names differ from store to store.
        var storefront: String
        var session: URLSession
        /// Waits before the next request.
        var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        var now: @Sendable () -> Date = { Date() }

        /// Apple's lookup, asked for the store of the region the user chose.
        static var real: Service {
            Service(
                endpoint: URL(string: "https://itunes.apple.com/lookup")!,
                storefront: Locale.current.region?.identifier.lowercased() ?? "us",
                session: URLSession(configuration: sessionConfiguration)
            )
        }

        /// No cookies, no cache of the system's, and no network the user limits.
        static var sessionConfiguration: URLSessionConfiguration {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.allowsConstrainedNetworkAccess = false
            configuration.allowsExpensiveNetworkAccess = false
            // Without a network a request fails at once and the apps are asked again later.
            configuration.waitsForConnectivity = false
            configuration.timeoutIntervalForRequest = 30
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            return configuration
        }
    }

    /// How many apps one request asks about.
    static let batchSize = 50
    /// The least time between two requests to the lookup: 20 requests a minute.
    static let interval: Duration = .seconds(3)
    /// How long an app the lookup could not be asked about waits before it is asked again.
    static let retryInterval: TimeInterval = 60 * 60

    private let library: Library
    private let service: Service
    /// When the latest request was made, or is to be made.
    private var latestRequest: Date?
    /// The apps being asked about now, in lower case.
    private var asking: Set<String> = []
    /// When each app that could not be asked about was last tried, in lower case.
    private var failures: [String: Date] = [:]
    private let logger = Logger(subsystem: "Interface", category: "AppStoreLookup")

    init(library: Library, service: Service) {
        self.library = library
        self.service = service
    }

    nonisolated var storefront: String { service.storefront }

    /// Asks the lookup about these apps, unless they are being asked about or were tried
    /// within the last hour, keeps what it says and returns it.
    /// - Parameters:
    ///   - bundleIDs: The apps, in lower case.
    ///   - known: What was kept of them before, whose artwork is read again only if its address changed.
    func ask(about bundleIDs: [String], known: [String: StoreApplicationRecord]) async -> [StoreApplicationRecord] {
        let now = service.now()
        let due = Array(Set(bundleIDs).filter { bundleID in
            !asking.contains(bundleID) && failures[bundleID].map { now.timeIntervalSince($0) > Self.retryInterval } ?? true
        }).sorted()
        asking.formUnion(due)
        defer { asking.subtract(due) }
        var answered: [StoreApplicationRecord] = []
        for start in stride(from: 0, to: due.count, by: Self.batchSize) {
            let batch = Array(due[start..<min(start + Self.batchSize, due.count)])
            do {
                let records = try await askApple(about: batch, known: known)
                try Task.checkCancellation()
                try await library.save(records)
                answered += records
                for bundleID in batch { failures[bundleID] = nil }
            } catch is CancellationError {
                break
            } catch {
                for bundleID in batch { failures[bundleID] = service.now() }
                logger.info("Apple's lookup could not be asked about \(batch.count) apps: \(error.localizedDescription, privacy: .public)")
            }
        }
        return answered
    }

    /// One request to the lookup about `bundleIDs`, then the artwork of each app it lists.
    private func askApple(about bundleIDs: [String], known: [String: StoreApplicationRecord]) async throws -> [StoreApplicationRecord] {
        try await waitForTurn()
        var components = URLComponents(url: service.endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "bundleId", value: bundleIDs.joined(separator: ",")),
            URLQueryItem(name: "country", value: service.storefront),
        ]
        let askedDate = service.now()
        let (data, response) = try await service.session.data(from: components.url!)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { throw URLError(.badServerResponse) }
        let expiryDate = askedDate.addingTimeInterval(Self.freshness(of: response))
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        let listed = Dictionary(answer.results.compactMap { result in result.bundleId.map { ($0.lowercased(), result) } }) { first, _ in first }
        var records: [StoreApplicationRecord] = []
        for bundleID in bundleIDs {
            var listing: StoreApplicationRecord.Listing?
            if let result = listed[bundleID], let name = ApplicationAppearance.displayName(result.trackName) {
                let artworkURL = result.artworkUrl512.flatMap(URL.init(string:))
                var artwork = known[bundleID]?.listing.flatMap { $0.artworkURL == artworkURL ? $0.artwork : nil }
                if artwork == nil, let artworkURL {
                    let (data, response) = try await service.session.data(from: artworkURL)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                    artwork = data
                }
                listing = StoreApplicationRecord.Listing(
                    storeID: result.trackId, name: name, seller: result.sellerName, artworkURL: artworkURL, artwork: artwork
                )
            }
            records.append(StoreApplicationRecord(
                bundleID: bundleID, storefront: service.storefront, askedDate: askedDate, expiryDate: expiryDate, listing: listing
            ))
        }
        return records
    }

    /// Waits until `interval` has passed since the latest request, and takes the next turn.
    private func waitForTurn() async throws {
        let now = service.now()
        let turn = latestRequest.map { max($0.addingTimeInterval(Self.interval / .seconds(1)), now) } ?? now
        latestRequest = turn
        let wait = turn.timeIntervalSince(now)
        if wait > 0 { try await service.pause(.seconds(wait)) }
    }

    /// How long a response stays fresh, in seconds (RFC 9111, 4.2.1 and 4.2.3): its
    /// `max-age`, less the `Age` a cache on the way gave it; none without a `max-age`.
    static func freshness(of response: HTTPURLResponse) -> TimeInterval {
        let directives = (response.value(forHTTPHeaderField: "Cache-Control") ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let maxAge = directives.first(where: { $0.hasPrefix("max-age=") }).flatMap({ TimeInterval($0.dropFirst("max-age=".count)) })
        else { return 0 }
        let age = response.value(forHTTPHeaderField: "Age").flatMap(TimeInterval.init) ?? 0
        return max(0, maxAge - age)
    }

    /// The part of the lookup's answer that is kept.
    private struct Answer: Decodable {
        struct Result: Decodable {
            let bundleId: String?
            let trackId: Int64?
            let trackName: String?
            let sellerName: String?
            let artworkUrl512: String?
        }

        let results: [Result]
    }
}
