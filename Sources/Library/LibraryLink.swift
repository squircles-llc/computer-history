import Foundation

/// A stable name for something in the library, as a URL that the app opens and that an
/// outside program can keep: in a note, a summary, its own memory.
///
/// Each kind is named by what does not change, so a link stays true through new versions
/// of the library, its compaction, and the deletion of old recordings:
/// - a moment by its time, as a marker is (recordings at that time may be gone; the time
///   still means the same moment);
/// - a span by the UUID it was given when it was recorded;
/// - a passage by the hash of its text, which is how the library keeps it once;
/// - an app, a site, a page or a file by the system's own name for it: the bundle
///   identifier, the host, the address, the path.
///
/// A link names nothing else once what it names is gone: it is then a link to nothing,
/// never to something that took its place.
nonisolated enum LibraryLink: Sendable, Hashable {
    case moment(Date)
    case span(UUID)
    /// The 16 bytes of the passage's hash (`passage.hash`).
    case passage(Data)
    case app(bundleID: String)
    case site(host: String)
    case page(address: String)
    case file(path: String)

    /// The scheme of the links the running build opens, from its Info.plist. A Debug build
    /// has its own, so that its links open the Debug build.
    static var scheme: String {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        guard let scheme = (types?.first?["CFBundleURLSchemes"] as? [String])?.first else {
            preconditionFailure("Links use the URL scheme the app declares, and this bundle declares none.")
        }
        return scheme
    }

    /// The kind, as the URL's host names it.
    var kind: String {
        switch self {
        case .moment: "moment"
        case .span: "span"
        case .passage: "passage"
        case .app: "app"
        case .site: "site"
        case .page: "page"
        case .file: "file"
        }
    }

    /// What names the thing within its kind, as the URL's path holds it before encoding.
    private var name: String {
        switch self {
        case .moment(let date): Self.format(date)
        case .span(let uuid): uuid.uuidString.lowercased()
        case .passage(let hash): hash.map { String(format: "%02x", $0) }.joined()
        case .app(let bundleID): bundleID
        case .site(let host): host
        case .page(let address): address
        case .file(let path): path
        }
    }

    /// The link as a URL of `scheme`: `<scheme>://<kind>/<name>`, the name one path segment.
    func url(scheme: String = Self.scheme) -> URL {
        // Everything but the unreserved characters is encoded, so a page's address or a
        // file's path stays one segment and reads back exactly.
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~:")
        let segment = name.addingPercentEncoding(withAllowedCharacters: unreserved) ?? name
        return URL(string: "\(scheme)://\(kind)/\(segment)")!
    }

    /// Reads a link of `scheme` back; `nil` for any other URL or a name that does not fit its kind.
    init?(url: URL, scheme: String = Self.scheme) {
        guard url.scheme?.lowercased() == scheme.lowercased(), let kind = url.host(percentEncoded: false) else { return nil }
        let path = url.path(percentEncoded: true)
        guard path.hasPrefix("/"), let name = String(path.dropFirst()).removingPercentEncoding, !name.isEmpty else { return nil }
        switch kind {
        case "moment":
            guard let date = Self.date(from: name) else { return nil }
            self = .moment(date)
        case "span":
            guard let uuid = UUID(uuidString: name) else { return nil }
            self = .span(uuid)
        case "passage":
            guard let hash = Self.bytes(fromHex: name), hash.count == 16 else { return nil }
            self = .passage(hash)
        case "app": self = .app(bundleID: name)
        case "site": self = .site(host: name.lowercased())
        case "page": self = .page(address: name)
        case "file": self = .file(path: name)
        default: return nil
        }
    }

    /// Round up to the millisecond so the link never opens before the frame or reading.
    static func moment(of date: Date) -> LibraryLink {
        .moment(Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded(.up) / 1000))
    }

    // MARK: Times

    /// How far before a written time what it is the time of can lie, in seconds: times are
    /// written to the millisecond, rounded up. It is a little less than one, so that what is
    /// written as the millisecond before is not reached through the rounding of `Date`.
    static let writtenPrecision = 0.000_998

    /// A time as links write it: ISO 8601 in UTC, to the millisecond.
    static func format(_ date: Date) -> String {
        formatter([.withInternetDateTime, .withFractionalSeconds]).string(from: date)
    }

    /// Reads a time written in ISO 8601, to the second or finer. A time with `Z` or an offset
    /// is in that zone; a time without one, as ISO 8601 has it, is local: in `timeZone`. A date
    /// alone stands for the start of that day in `timeZone`.
    ///
    /// The text's form is matched whole first: `ISO8601DateFormatter` reads a time at the start
    /// of a text and ignores what follows, so it reads `2026-12-10T14:03` as the start of that
    /// day. It reads and writes the exact millisecond; `Date.ISO8601FormatStyle` cuts the
    /// fraction instead, and writes 0.862 s, which is a little less in binary, as 0.861 s.
    static func date(from text: String, timeZone: TimeZone = .current) -> Date? {
        let text = text.trimmingCharacters(in: .whitespaces)
        var options: ISO8601DateFormatter.Options
        if let match = text.wholeMatch(of: #/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})?/#) {
            options = match.2 == nil ? [.withFullDate, .withTime, .withColonSeparatorInTime] : .withInternetDateTime
            if match.1 != nil { options.insert(.withFractionalSeconds) }
        } else if text.wholeMatch(of: #/\d{4}-\d{2}-\d{2}/#) != nil {
            options = .withFullDate
        } else {
            return nil
        }
        let formatter = Self.formatter(options)
        formatter.timeZone = timeZone
        return formatter.date(from: text)
    }

    /// A formatter made for each use: formatters are not `Sendable`.
    private static func formatter(_ options: ISO8601DateFormatter.Options) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = options
        return formatter
    }

    private static func bytes(fromHex text: String) -> Data? {
        guard text.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
