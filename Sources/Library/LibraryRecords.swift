import CoreGraphics
import Foundation

/// The attempts to measure or decode a finished file, a movie or a sound, that failed. They tell
/// a file that cannot be read from a disk that fails.
nonisolated struct MeasuringAttempts {
    private var unreadable: (count: Int, since: ContinuousClock.Instant)?
    private var last: ContinuousClock.Instant?

    /// The file could not be measured. The cause can pass, so it takes at least three attempts
    /// over six pauses. An error of the disk is not the file's, unless the library saved
    /// something since the attempt before: then the disk works.
    /// - Returns: Whether the file is taken for one that cannot be read.
    mutating func failed(
        _ error: any Error, at now: ContinuousClock.Instant, lastSaved: ContinuousClock.Instant?, pause: Duration
    ) -> Bool {
        let diskWorks = lastSaved.flatMap { saved in last.map { $0 < saved } } ?? false
        last = now
        guard diskWorks || !Self.isOfTheDisk(error) else { return false }
        unreadable = ((unreadable?.count ?? 0) + 1, unreadable?.since ?? now)
        return unreadable.map { $0.count >= 3 && now - $0.since >= pause * 6 } ?? false
    }

    /// Whether the disk failed or is gone, which every file on it would meet.
    private static func isOfTheDisk(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain, [EIO, ENXIO, ENODEV].contains(Int32(error.code)) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isOfTheDisk) ?? false
    }
}

/// The chunks whose movies are finished and that are not sealed, as anyone can ask without
/// waiting for the library.
nonisolated struct WaitingChunks {
    struct Chunk {
        let startDate: Date
        var relativePath: String
        /// What the movie holds, once it is known.
        var content: (frameCount: Int, byteCount: Int64)?
        /// Whether an earlier run of the app left it. That its movie cannot be read then says
        /// nothing about what is recorded now.
        var isFromEarlierRun = false
        /// Why the last attempt failed, for the warning. It stays until the chunk is sealed,
        /// gone or set aside.
        var failure: (any Error)?
        var failureCount = 0
        var retryDate: ContinuousClock.Instant?
        private var measuring = MeasuringAttempts()

        var canBeTried: Bool { retryDate.map { $0 <= .now } ?? true }

        init(startDate: Date, relativePath: String, content: (frameCount: Int, byteCount: Int64)? = nil, isFromEarlierRun: Bool = false) {
            self.startDate = startDate
            self.relativePath = relativePath
            self.content = content
            self.isFromEarlierRun = isFromEarlierRun
        }

        /// The movie could not be measured (`MeasuringAttempts`).
        /// - Returns: Whether the movie is taken for one that cannot be read.
        mutating func couldNotBeMeasured(
            _ error: any Error, at now: ContinuousClock.Instant, lastSaved: ContinuousClock.Instant?, pause: Duration
        ) -> Bool {
            if !isFromEarlierRun { failure = error }
            failureCount += 1
            retryDate = now + pause
            return measuring.failed(error, at: now, lastSaved: lastSaved, pause: pause)
        }
    }

    /// By their identifiers.
    var chunks: [Int64: Chunk] = [:]
    /// The chunks whose movies cannot be read. They keep their rows and files and wait for
    /// nothing in this run. The next launch tries them again.
    var setAside: Set<Int64> = []

    /// The start of the oldest one: frames from then on may be unreadable.
    var earliest: Date { chunks.values.map(\.startDate).min() ?? .distantFuture }
    var failure: (any Error)? { chunks.values.filter { $0.failure != nil }.min { $0.startDate < $1.startDate }?.failure }
    var canBeTried: Bool { chunks.values.contains(where: \.canBeTried) }
}

/// One movie file holding consecutive frames of a single display.
nonisolated struct ChunkRecord: Sendable {
    /// Frames are stored at this nominal rate, so frame `n` sits at `n / frameRate` seconds.
    static let frameRate: Int32 = 30

    /// Measure the file itself. A size recorded while a movie was open can be stale.
    static func byteCount(at url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let count = attributes[.size] as? Int64 else { throw CocoaError(.fileReadUnknown) }
        return count
    }

    let id: Int64
    let relativePath: String
    let displayID: UInt32
    let width: Int
    let height: Int
    let startDate: Date
    /// Pixels per point of the display when the chunk was recorded, where that is known.
    var scale: Double? = nil
}

nonisolated struct FrameRecord: Sendable {
    let id: Int64
    let date: Date
    let chunkID: Int64
    let chunkIndex: Int
    /// The span of the window that was in front, when one was recorded.
    let windowSpanID: Int64?
}

/// What is known about the text of a frame or of a sound.
nonisolated enum TextState: Int64, Sendable {
    /// Nobody has tried to read it yet: it waits, or it was passed over while others were read.
    case notRead = 0
    /// It was read. It has the text that was found, or none because none was found.
    case read = 1
    /// It cannot be read: a frame's image cannot be decoded, or a sound's file cannot be read.
    case unreadable = 2
    /// Reading a frame was begun and did not finish: Vision failed, or took longer than its
    /// time limit. That happens while other work keeps the Neural Engine busy, so it says
    /// more about the Mac at the time than about the frame. It is read again, after the
    /// frames nobody has tried.
    case unfinished = 3
}

/// A frame whose text has not been read, with what reading it needs.
nonisolated struct FrameAwaitingText: Sendable {
    let frame: FrameReference
    /// The front window's frame in global display coordinates, when it is on record.
    let windowFrame: CGRect?
}

/// The recognized text of a frame: one line per entry, with its box in the image.
nonisolated struct FrameContent: Sendable, Equatable {
    struct Line: Sendable, Equatable {
        let text: String
        /// Unit rectangle with a top-left origin.
        let box: CGRect
        /// Whether the line lies in the frontmost window rather than behind or beside it.
        var isInFrontWindow = false
    }

    /// Lines of the frontmost window first, then the rest; each group in reading order.
    let lines: [Line]

    /// The text of the frontmost window, one line per row.
    var frontText: String { text(inFrontWindow: true) }
    /// The text outside the frontmost window, one line per row.
    var otherText: String { text(inFrontWindow: false) }

    private func text(inFrontWindow: Bool) -> String {
        lines.filter { $0.isInFrontWindow == inFrontWindow }.map(\.text).joined(separator: "\n")
    }

    /// Boxes packed as four little-endian `UInt16` per line (x, y, width, height over 65535).
    var packedBoxes: Data {
        var data = Data(capacity: lines.count * 8)
        for line in lines {
            for value in [line.box.minX, line.box.minY, line.box.width, line.box.height] {
                let scaled = UInt16((min(max(value, 0), 1) * 65535).rounded())
                withUnsafeBytes(of: scaled.littleEndian) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    init(lines: [Line]) {
        self.lines = lines.filter(\.isInFrontWindow) + lines.filter { !$0.isInFrontWindow }
    }

    /// Marks each line as inside or outside the frontmost window. A line belongs to the
    /// window when more than half of its box lies inside.
    /// - Parameter window: The window as a unit rectangle with a top-left origin.
    func partitioned(byFrontWindow window: CGRect?) -> FrameContent {
        FrameContent(lines: lines.map { line in
            var line = line
            let overlap = window.map { line.box.intersection($0) } ?? .null
            let area = line.box.width * line.box.height
            line.isInFrontWindow = !overlap.isNull && area > 0 && overlap.width * overlap.height / area > 0.5
            return line
        })
    }

    init(frontText: String, otherText: String, packedBoxes: Data) {
        func rows(_ text: String, isInFrontWindow: Bool) -> [(String, Bool)] {
            text.isEmpty ? [] : text.components(separatedBy: "\n").map { ($0, isInFrontWindow) }
        }
        let texts = rows(frontText, isInFrontWindow: true) + rows(otherText, isInFrontWindow: false)
        let values = packedBoxes.withUnsafeBytes { buffer in
            stride(from: 0, to: buffer.count - 1, by: 2).map {
                CGFloat(UInt16(littleEndian: buffer.loadUnaligned(fromByteOffset: $0, as: UInt16.self))) / 65535
            }
        }
        lines = texts.enumerated().compactMap { index, row in
            let base = index * 4
            guard base + 3 < values.count else { return nil }
            return Line(
                text: row.0, box: CGRect(x: values[base], y: values[base + 1], width: values[base + 2], height: values[base + 3]),
                isInFrontWindow: row.1
            )
        }
    }
}

/// Everything needed to show a frame: where its image lives and what was frontmost.
nonisolated struct FrameReference: Sendable, Identifiable, Equatable {
    let id: Int64
    let date: Date
    let chunkRelativePath: String
    let chunkIndex: Int
    let bundleID: String
    let appName: String
    let windowTitle: String?
    let url: String?
    /// Pixels per point of the display the frame was recorded on, where that is known.
    var scale: Double? = nil
    /// The display the frame was recorded on, where that is known.
    var displayID: UInt32? = nil
}

nonisolated struct SearchQuery: Sendable, Equatable {
    var text = ""
    /// The apps whose windows the moments found must be of; empty for every app.
    var bundleIDs: Set<String> = []
    /// The sites, by host, whose pages the windows of the moments found must show; empty for
    /// any window.
    var hosts: Set<String> = []
    var isLimitedToMarked = false
    /// The stretch of time the moments found must fall in; `nil` for all time.
    var period: DateInterval?
    /// The people the results must be about; empty for anyone. Any one of them will do. A
    /// result is an interaction with one of them, a moment found by the words in a stretch
    /// about one of them (`Library.stretches(ofInteractionsWith:windows:period:own:)`), or a moment found by one of their
    /// names, which says so (`SearchResult.nameMatch`).
    var people: [SearchPerson] = []

    /// The handles of the people.
    var handles: Set<PersonHandle> { people.reduce(into: []) { $0.formUnion($1.handles) } }

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespaces).isEmpty && bundleIDs.isEmpty && hosts.isEmpty && !isLimitedToMarked && period == nil && handles.isEmpty
    }

    /// The windows the moments found must be of.
    var windows: WindowCondition { WindowCondition(bundleIDs: bundleIDs, hosts: hosts) }

    /// The query's words as typed, between spaces, for the word index, which splits and
    /// folds them by its own rules: the case of a word and the characters that join a name
    /// tell where its parts begin.
    var words: [Substring] {
        text.split(whereSeparator: \.isWhitespace).filter { $0.contains { $0.isLetter || $0.isNumber } }
    }

    var terms: [String] { words.map(String.init) }

    /// The model needs text to judge. Markers keep their own order.
    var canBeReranked: Bool { !isLimitedToMarked && !words.isEmpty }
}

/// A person a search is about: their handles, which are what the system's records know them
/// by, and the name of their card of the user's contacts when one holds the handles.
nonisolated struct SearchPerson: Sendable, Hashable {
    var handles: Set<PersonHandle>
    var name: String?
}

/// A name a person goes by (`Library.names(of:own:)`).
nonisolated struct PersonName: Sendable, Hashable {
    let name: String
    /// Whether the system gave the name with a handle of someone else as well, so that the
    /// name alone does not say which of them is meant.
    let isShared: Bool
}

/// A stretch in which a window titled with a name of a person was in front
/// (`Library.windows(titled:inApplicationsOf:)`).
nonisolated struct TitledWindow: Sendable, Equatable {
    /// The window's span.
    let spanID: Int64
    let stretch: DateInterval
    /// The title, which is the name.
    let name: String
}

/// Why a search about a person found a moment that no record of the system ties to them:
/// the moment holds one of the person's names, as text. It is a match of a name, which two
/// people can share, and never a statement of who the moment was with.
nonisolated struct NameMatch: Sendable, Hashable {
    enum Place: Sendable, Hashable {
        /// The window in front was titled with the name, in an app the person has interactions in.
        case windowTitle
        /// The text seen or heard holds the words of the name.
        case text
    }

    let place: Place
    let name: PersonName
}

/// What a search with apps, sites, a period or people is kept to, worked out once for the
/// search (`Library.scope(of:periods:withPictures:)`), so that every order ranks only what falls inside it.
nonisolated struct SearchScope: Sendable {
    /// The windows; empty for every window.
    let windows: WindowCondition
    /// The stretches of time, in order and apart; `nil` for all time.
    let periods: [DateInterval]?
    /// The readings of the frames of those windows in the stretches, and those that spans held
    /// in them: those windows' descriptions and text, or, with no windows asked for, any span's.
    let readings: IdentifierSet
    /// The entries that those readings show.
    let entries: IdentifierSet
    /// The pictures that frames of those windows showed in the stretches; `nil` when not asked for.
    let pictures: IdentifierSet?
    /// How many times a frame had got pictures when `pictures` was made: one can get others while the search runs
    /// (`Library.pictures(nearestTo:limit:in:appearanceLimit:)`).
    var pictureChangeCount = 0
    /// When the readings and the entries were last shown inside, for an agent. The rows of
    /// both are numbered as they were first stored, which an excluded app can have caused.
    let lastShown: (readings: Recency, entries: Recency)?
}

/// For each of a library's readings or entries, when it was last shown, as a key that is
/// higher the later that was. Of two that were shown at one time, a picture's text comes
/// before a window's, what played and what was said, and a later place in a text before
/// an earlier one; then the one of the later row that showed it. A row's number keeps its
/// order among the permitted rows whatever hidden rows were stored between, which the
/// identifier of a reading or an entry does not: it is given where the text was first shown.
nonisolated struct Recency: Sendable {
    struct Key: Comparable, Sendable {
        var number: UInt64 = 0
        /// The row that showed it: a frame for a picture's text, a span for the others.
        var row: UInt64 = 0

        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.number, lhs.row) < (rhs.number, rhs.row) }
    }

    /// The keys, at the identifiers; zero for none. They are in blocks, since a library has
    /// millions, and one array of them would be copied whole each time it has to grow.
    private var blocks: [[Key]] = []
    private static let blockSize = 4_096
    private static let emptyBlock = [Key](repeating: Key(), count: blockSize)

    /// All the keys in one, each as its number then its row, as the word index reads them.
    var values: [UInt64] {
        var values: [UInt64] = []
        values.reserveCapacity(blocks.count * Self.blockSize * 2)
        // A key is its two numbers, in order.
        precondition(MemoryLayout<Key>.stride == 2 * MemoryLayout<UInt64>.stride && MemoryLayout<Key>.offset(of: \.row) == MemoryLayout<UInt64>.stride)
        for block in blocks {
            block.withUnsafeBytes { values.append(contentsOf: $0.assumingMemoryBound(to: UInt64.self)) }
        }
        return values
    }

    /// What a place in the text of a shown reading adds to the reading's number.
    private static let places: UInt64 = 1 << 20

    enum Place: UInt64 {
        case speech, nowPlaying, window, picture

        init(ofSpan kind: String) {
            self = switch kind {
            case SpanRecord.speechKind: .speech
            case SpanRecord.nowPlayingKind: .nowPlaying
            default: .window
            }
        }
    }

    static func key(at time: Double, in place: Place, row: Int64) -> Key {
        // Milliseconds since 1970 take 42 bits until the year 2109.
        let milliseconds = UInt64(min(max(time, 0) * 1_000, Double((1 << 42) - 1)))
        return Key(number: (milliseconds * 4 + place.rawValue) * places, row: UInt64(max(row, 0)))
    }

    /// The key of an entry at a place in the text of a reading whose key is `reading`.
    static func key(_ reading: Key, atPosition position: Int64) -> Key {
        Key(number: reading.number + min(UInt64(max(position, 0)), places - 1), row: reading.row)
    }

    subscript(identifier: Int64) -> Key {
        let (block, index) = Int(identifier).quotientAndRemainder(dividingBy: Self.blockSize)
        return identifier >= 0 && block < blocks.count ? blocks[block][index] : Key()
    }

    mutating func raise(_ identifier: Int64, to key: Key) {
        if self[identifier] < key { set(identifier, to: key) }
    }

    /// Sets the key also when it is lower: the latest place that showed the text went.
    mutating func set(_ identifier: Int64, to key: Key) {
        guard identifier >= 0 else { return }
        let (block, index) = Int(identifier).quotientAndRemainder(dividingBy: Self.blockSize)
        while block >= blocks.count { blocks.append(Self.emptyBlock) }
        blocks[block][index] = key
    }
}

/// An entry that the semantic index found close in meaning to a query.
nonisolated struct RelatedEntry: Sendable, Equatable {
    let entryID: Int64
    /// Cosine similarity between the query and the entry.
    let score: Float
}

/// The text of an entry, which is what search ranks: a passage in the document it was read
/// in, or a document's description by itself.
nonisolated struct EntryText: Sendable, Equatable {
    let id: Int64
    /// The title of the document's window, when the entry has a document and it has a title.
    var title: String?
    /// The address of the page the document's window shows.
    var address: String?
    /// The file the document's window shows, as its app names it.
    var document: String?
    /// The passage's text; `nil` for a description by itself.
    var passage: String?
    /// The names of the apps whose windows showed the document, as each app was named then.
    var applications: [String] = []
    /// Which apps gave the index those names. A window can go before its entry does.
    var applicationIDs: Set<String> = []

    /// What the index of words holds: the names of the apps, the title, the address and the
    /// file, each on a line of its own, then the passage. A search names a moment by its app
    /// as often as by what it showed ("budget in Numbers").
    var words: String {
        (applications + [title, address, document, passage].compactMap(\.self)).joined(separator: "\n")
    }

    /// What the embedding model reads beside the title: the passage; for a description by
    /// itself the address and the file, or the title when it has neither.
    var content: String {
        if let passage { return passage }
        let lines = [address, document].compactMap(\.self)
        return lines.isEmpty ? title ?? "" : lines.joined(separator: "\n")
    }
}

/// How an app looks: what stands for it when it is no longer installed on this Mac or on
/// the user's other devices.
nonisolated struct ApplicationAppearance: Sendable, Equatable {
    /// Empty names from older window records and system or store lookups must leave
    /// the next source of a display name available.
    static func displayName(_ name: String?) -> String? {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return name
    }

    /// The app's name as the system gave it; `nil` in a look saved before names were.
    var name: String? = nil
    /// The app's icon as PNG data.
    let icon: Data
    /// The sRGB components of the color that stands for the app on the timeline.
    let red: Double
    let green: Double
    let blue: Double
}

/// What Apple's lookup of the App Store said of an app, when it was asked.
nonisolated struct StoreApplicationRecord: Sendable, Equatable {
    /// What the store lists for the app, as Apple gave it.
    struct Listing: Sendable, Equatable {
        /// The App Store's identifier of the app.
        let storeID: Int64?
        let name: String
        /// Who sells the app.
        let seller: String?
        /// Where the artwork was read from, to read it only when it changes.
        let artworkURL: URL?
        /// The artwork as Apple gave it: a square picture without the icon's shape.
        let artwork: Data?
    }

    /// The bundle identifier in lower case.
    let bundleID: String
    /// The country code of the store asked.
    let storefront: String
    let askedDate: Date
    /// Until when the answer holds, as the lookup's response said.
    let expiryDate: Date
    /// `nil` when the store knew no such app.
    let listing: Listing?
}

/// A web site seen in a window, by its host, with the icon the site gives for itself.
nonisolated struct SiteRecord: Sendable, Equatable {
    let host: String
    /// The icon as PNG data; `nil` when the site was asked and gave none.
    let icon: Data?
    /// When the site was asked for its icon.
    let checkedDate: Date

    /// The host of a page's address, as sites are kept: in lowercase, for web pages only.
    static func host(of address: String) -> String? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host(), !host.isEmpty else { return nil }
        return host.lowercased()
    }

    /// A host as the app names the site: without the "www." that most sites put before their name.
    static func name(of host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

nonisolated struct SearchResult: Sendable, Identifiable {
    /// The thing that matched. Multiple sentences may share one picture.
    enum ID: Sendable, Hashable {
        case frame(Int64)
        case speech(Int64)
        /// A text that was held, or something that played, at a moment with no picture, by
        /// its span.
        case span(Int64)
        /// A marker at a moment with no picture, by its time.
        case marker(Date)
        case interaction(InteractionRecord.Row)
    }

    let id: ID
    /// The frame the result shows. An interaction has one when this Mac recorded its moment
    /// (`Library.recordedFrames(at:)`), and none otherwise. What was said, a text and what
    /// played have none when no picture was recorded then or none is left.
    let frame: FrameReference?
    /// The app of a result that has no frame to name it, when known.
    var bundleID: String?
    /// The interaction the result is, for a result that is one.
    let interaction: InteractionRecord?
    /// The moment the result stands for: the marker's time for a moment at a marker, the
    /// interaction's start for an interaction, the first matching instant of a sentence
    /// for speech, or the observation time for text or playback metadata over an
    /// earlier still. Otherwise the frame's date.
    let date: Date
    /// Boxes of the lines that match the query, as unit rectangles with a top-left origin.
    /// There are some only when the frame's text holds every word of the query.
    let matches: [CGRect]
    /// The picture of the frame that the picture model matched with the query, when it
    /// matched one.
    var picture: FoundPicture?
    /// Whether the picture put the result where it stands: the picture found it alone, or
    /// counted for more than the text that found it. The picture is called out only then.
    var isFoundByPicture = false
    /// The entry that led to the result, when text did.
    var entryID: Int64?
    /// The passage of the entry that led to the result, when text did and the entry has
    /// one: a window found by its description alone has none.
    var passageID: Int64?
    /// The entries whose passages together held every query word across multiple front-window
    /// passages when no single passage held them all, in passage order, so the reranker can
    /// inspect only those matching passages.
    var crossPassageEntryIDs: [Int64] = []
    /// The app that played a matched sentence, when known. The frame can show another app.
    var playbackBundleID: String?
    /// The ranking model's probability that the text of the entry that led to the result
    /// answers the query, when the model judged it.
    var answerProbability: Float?
    /// Other moments that would look the same as this one, best first.
    /// Search shows one result for them all.
    var others: [SearchResult] = []
    /// The name that led a search about a person to the result, when no interaction and no
    /// stretch about one did.
    var nameMatch: NameMatch?
    /// Why the result was found, where the picture shown does not show it: in their order,
    /// what was found and where.
    var reasons: [MatchReason] = []

    /// Why a result was found, where the frame shown does not mark the words of the query.
    enum MatchReason: Sendable, Equatable {
        /// What a picture shows matched the query.
        case picture
        /// Text matched by its meaning, without the query's words.
        case similarWording
        /// What was said matched.
        case speech
        /// Text that the window held but did not show matched.
        case hiddenWindowText
        /// What played then matched: its title, artist or album.
        case nowPlaying
    }

    init(
        frame: FrameReference, date: Date, matches: [CGRect], picture: FoundPicture? = nil, isFoundByPicture: Bool = false,
        entryID: Int64? = nil, passageID: Int64? = nil, speechID: Int64? = nil
    ) {
        self.init(
            moment: SearchMoment(
                place: .frame(frame), date: date, picture: picture, isFoundByPicture: isFoundByPicture, entryID: entryID, passageID: passageID,
                speechID: speechID
            ),
            matches: matches
        )
    }

    init(moment: SearchMoment, matches: [CGRect]) {
        id = moment.id
        frame = moment.frame
        bundleID = moment.bundleID
        interaction = nil
        date = moment.date
        self.matches = matches
        picture = moment.picture
        isFoundByPicture = moment.isFoundByPicture
        entryID = moment.entryID
        passageID = moment.passageID
        crossPassageEntryIDs = moment.crossPassageEntryIDs
        playbackBundleID = moment.playbackBundleID
    }

    init(interaction: InteractionRecord, frame: FrameReference?) {
        id = .interaction(interaction.row)
        self.frame = frame
        self.interaction = interaction
        date = interaction.date
        matches = []
    }

    /// Whether a model judged the moment shown to answer the query, each at its own decision
    /// point: the reranking model its text (`RerankedOrder.decisionProbability`), or the
    /// picture model its picture (`Library.surePictureProbability`). It says something only
    /// of a list that the second stage ordered (`RerankedOrder`): before it no text is judged.
    var isJudgedClose: Bool {
        (answerProbability ?? 0) > RerankedOrder.decisionProbability || (picture?.probability ?? 0) >= Library.surePictureProbability
    }

    /// Where the frame shows the picture that led to the result, in the terms of `matches`.
    var pictureBox: CGRect? { isFoundByPicture ? picture?.box : nil }

    // Two results would look like the same thing in the list when the matched lines have
    // the same size, or when the same window was showing within five minutes.

    /// Whether the first matched lines of the two results have the same size.
    func hasMatchOfSameSize(as other: SearchResult) -> Bool {
        // A line on a still screen says nothing about which words were spoken.
        guard case .frame = id, case .frame = other.id, let match = matches.first, let otherMatch = other.matches.first else { return false }
        return abs(match.width - otherMatch.width) + abs(match.height - otherMatch.height) < 0.01
    }

    /// Whether the result is of the same window as this one within five minutes of it.
    func showsSameWindow(shortlyBeside other: SearchResult) -> Bool {
        guard interaction == nil, other.interaction == nil else { return false }
        guard let frame, let picture = other.frame else {
            // With no picture, what was found at one time is one moment, and a passage stays
            // the same while the text around it changes.
            guard frame == nil, other.frame == nil else { return false }
            return date == other.date || (passageID != nil && passageID == other.passageID && bundleID == other.bundleID && abs(date.timeIntervalSince(other.date)) <= 300)
        }
        return frame.bundleID == picture.bundleID && frame.windowTitle == picture.windowTitle && frame.url == picture.url
            && abs(date.timeIntervalSince(other.date)) <= 300
    }
}

/// A picture of a frame that the picture model matched with a query.
nonisolated struct FoundPicture: Sendable, Equatable {
    /// Where the frame shows it, as a unit rectangle with a top-left origin.
    let box: CGRect
    /// The model's own probability that the picture and the query belong together.
    let probability: Float
}

/// A moment on its way to becoming a search result.
nonisolated struct SearchMoment: Sendable, Identifiable {
    /// What stands for the moment.
    enum Place: Sendable {
        /// The frame that shows it.
        case frame(FrameReference)
        /// The span of what was found, where the moment has no picture: none was recorded
        /// then, or none is left. The app is the one the span is of, when known.
        case span(Int64, bundleID: String?)
        /// The time of a marker with no picture, and the app in front then, when known.
        case marker(Date, bundleID: String?)
    }

    private(set) var place: Place
    private(set) var date: Date
    /// The picture of the frame that matched the query, when one did.
    var picture: FoundPicture?
    /// Whether the picture led here (`SearchResult.isFoundByPicture`).
    var isFoundByPicture = false
    /// The entry that led here, when text did.
    var entryID: Int64?
    /// The passage of the entry that led here, when text did and the entry has one.
    var passageID: Int64?
    /// The entries whose passages together held every query word across multiple front-window
    /// passages when no single passage held them all, in passage order.
    var crossPassageEntryIDs: [Int64] = []
    /// Where the text that led here was read, when text did.
    var source: TextReading.Source?
    /// Whether the text led here by its meaning alone, none of the query's words.
    var isFoundByMeaningAlone = false
    /// The sentence that matched, regardless of when the screen changed.
    var speechID: Int64?
    /// The source app of the matching sentence, for an app's own sound track.
    var playbackBundleID: String?

    /// Shared by the orders of search that found the same moment.
    var id: SearchResult.ID {
        if let speechID { return .speech(speechID) }
        return switch place {
        case .frame(let frame): .frame(frame.id)
        case .span(let id, _): .span(id)
        case .marker(let date, _): .marker(date)
        }
    }

    var frame: FrameReference? { if case .frame(let frame) = place { frame } else { nil } }

    /// The same moment, shown at another frame of what led to it.
    func shown(at frame: FrameReference) -> SearchMoment {
        var moment = self
        moment.place = .frame(frame)
        moment.date = frame.date
        return moment
    }

    var bundleID: String? {
        switch place {
        case .frame: nil
        case .span(_, let bundleID), .marker(_, let bundleID): bundleID
        }
    }
}

nonisolated struct LibraryStatistics: Sendable {
    let byteCount: Int64
    let earliestDate: Date?
}

/// Highest identifiers in use, from which the capture pipeline continues numbering.
nonisolated struct IdentifierSeeds: Sendable {
    let chunk: Int64
    let frame: Int64
}

/// A passage of text as the library keeps it: once, by the hash of its text.
nonisolated struct PassageRecord: Sendable, Equatable {
    let id: Int64
    /// The 16 bytes that name it (`LibraryLink.passage`).
    let hash: Data
    let text: String
    /// The first moment it was there; `nil` when nothing that held it is left.
    let firstDate: Date?
    /// The last moment it was there, as search gives it.
    let lastDate: Date?
}
