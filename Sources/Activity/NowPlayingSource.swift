import Foundation
import OSLog
import Synchronization

/// What the system says plays on this Mac: the app, the item and its picture, as a span of
/// kind `nowPlaying` while it plays (`NowPlayingValue`).
///
/// The system's media service answers only processes that Apple signed. Two ways ask it
/// from such a process:
/// - The helper (`NowPlayingHelperProcess`): the system's `perl` loads the app's own library
///   and writes a line each time what plays changes. It is the way used first: it hears of a
///   change at once and gives the item's picture.
/// - The script (`NowPlayingScript`): `osascript` asks the same service once, read every few
///   seconds while some app plays sound. It is used when the helper reached
///   `helperExitLimit` or gave no answer while it should have.
///
/// A way should have answered when an app that this Mac has played from (`knownPlayers`)
/// plays sound, as Core Audio says. When neither way answers then for `silenceLimit` reads
/// in a row, the source is not available until the app runs again, and says so as a span
/// of kind `unavailable` with the identifier `nowPlaying`.
///
/// The system names the app that plays, not its window. So what a browser plays while it
/// has a private window open is not recorded, from whichever of its windows it plays: the
/// source says instead, as a span of kind `unavailable` with the identifier `nowPlaying`,
/// that the browser played and was left out (`privateWindowReason`), or that whether it had
/// a private window could not be told (`privateWindowUnknownReason`). Once a play is left
/// out, what that browser plays stays left out until the system says nothing plays or another
/// app plays, even after the private window closes: it may be what that window played or
/// plays next, and a play's span would begin where the play began.
nonisolated final class NowPlayingSource: StateSource {
    /// The identifier of the `unavailable` span while what plays cannot be read.
    static let identifier = "nowPlaying"
    /// Its reason: the system gave neither way an answer while an app played.
    static let notAnsweringReason = "notAnswering"
    /// Its reason: a browser played while it had a private window open.
    static let privateWindowReason = "privateWindow"
    /// Its reason: a browser played and whether it had a private window open could not be
    /// told: the browser did not answer.
    static let privateWindowUnknownReason = "privateWindowUnknown"
    /// How many unexpected exits in one run of the app make the source use the script.
    static let helperExitLimit = 3
    /// How many reads in a row without an answer, while an app that plays sound has played
    /// before, make a way count as not answering: half a minute at the log's interval.
    static let silenceLimit = 6

    /// What the source can call on.
    struct Methods: Sendable {
        /// Starts the helper; `nil` when it cannot be started.
        var startHelper: @Sendable (_ onAnswer: @escaping @Sendable (NowPlayingAnswer) -> Void, _ onExit: @escaping @Sendable (Int32) -> Void) -> (
            any NowPlayingHelper
        )?
        /// Asks the system once through the script.
        var askScript: @Sendable () async -> NowPlayingAnswer?
        /// The apps that play sound now, by bundle identifier: the app each playing process works for (`AudioProcess.inUse`).
        var soundPlayers: @Sendable () -> Set<String>
        /// The apps that this Mac has played from before, by bundle identifier.
        var knownPlayers: @Sendable () async -> Set<String>
        /// Whether an app is a browser with a private window open (`PrivateWindows`); `nil`
        /// when it cannot be told.
        var hasPrivateWindow: @Sendable (String) -> Bool?
    }

    /// A way of reading what plays.
    enum Method: String, Sendable {
        case helper = "NowPlayingHelper"
        case script = "NowPlayingScript"
    }

    private struct Unavailable: Encodable {
        let reason: String
        /// The app left out, for a reason that names one.
        var bundleID: String?
    }

    private struct State {
        var method: Method? = .helper
        var helper: (any NowPlayingHelper)?
        var helperExits = 0
        /// An answer or exit may already be on its way when the helper is stopped.
        var generation = 0
        /// The helper's last answer.
        var answer: NowPlayingAnswer?
        var announce: (@Sendable (Set<String>) -> Void)?
        /// When the source began to listen: no play began before it, as far as the app knows.
        var listeningSince = Date.distantPast
        var silentReads = 0
        var knownPlayers: Set<String>?
        /// The answer the play that goes on began with.
        var playing: NowPlayingAnswer?
        /// The play left out last, and why: it stays left out until it ends or another
        /// begins, also across a moment when the system gives no answer.
        var leftOut: (play: NowPlayingAnswer, reason: String)?
    }

    let kinds: Set<String> = [SpanRecord.nowPlayingKind, SpanRecord.unavailableKind]
    let recordingSwitch: RecordingSwitch? = .nowPlaying
    private let methods: Methods
    private let state = Mutex(State())
    private let logger = Logger(subsystem: "Activity", category: "NowPlayingSource")

    init(methods: Methods) {
        self.methods = methods
    }

    /// The way in use; `nil` once neither answers.
    var method: Method? { state.withLock(\.method) }

    func startListening(announcing announce: @escaping @Sendable (Set<String>) -> Void) {
        state.withLock {
            $0.announce = announce
            $0.listeningSince = Date()
        }
        startHelperIfDue()
    }

    func stopListening() {
        let helper = state.withLock {
            $0.generation += 1
            $0.announce = nil
            $0.answer = nil
            $0.playing = nil
            $0.silentReads = 0
            defer { $0.helper = nil }
            return $0.helper
        }
        helper?.stop()
    }

    func read() async -> [StateReading] {
        let (method, helperAnswer, listeningSince, generation) = state.withLock { ($0.method, $0.answer, $0.listeningSince, $0.generation) }
        guard let method else {
            return [StateReading(kind: SpanRecord.unavailableKind, identifier: Self.identifier, value: Unavailable(reason: Self.notAnsweringReason))]
        }
        let soundPlayers = methods.soundPlayers()
        let answer: NowPlayingAnswer?
        switch method {
        case .helper: answer = helperAnswer
        // Without sound nothing plays, and the script is not run.
        case .script: answer = soundPlayers.isEmpty ? nil : await methods.askScript()
        }
        await checkHealth(of: method, answer: answer, soundPlayers: soundPlayers, generation: generation)
        // An app refines what it said of an item as it loads it, such as its length to the
        // millisecond: the play goes on as it began.
        // While a play is left out, the app that played it stays left out until the system
        // says that nothing plays, or another app plays: also when the item changes, when an
        // answer lacks the app, and when no answer comes.
        let (play, leftOutReason) = state.withLock { state -> (NowPlayingAnswer?, String?) in
            guard state.generation == generation else { return (nil, nil) }
            if let leftOut = state.leftOut {
                let isLeftOutApp = answer.map { answer in
                    let application = answer.parentBundleID ?? answer.bundleID
                    return application == nil || application == leftOut.play.parentBundleID ?? leftOut.play.bundleID
                } ?? true
                if isLeftOutApp, answer?.isPlaying != false {
                    state.playing = leftOut.play
                    return (leftOut.play, leftOut.reason)
                }
                state.leftOut = nil
            }
            guard let answer, answer.isPlaying else {
                state.playing = nil
                return (nil, nil)
            }
            if let playing = state.playing, playing.isSamePlay(as: answer) { return (playing, nil) }
            state.playing = answer
            return (answer, nil)
        }
        guard let reading = play?.reading(method: method, since: listeningSince), let application = reading.bundleID else { return [] }
        let reason: String
        if let leftOutReason {
            reason = leftOutReason
        } else {
            switch methods.hasPrivateWindow(application) {
            case false?: return [reading]
            case true?: reason = Self.privateWindowReason
            case nil: reason = Self.privateWindowUnknownReason
            }
            if let play { state.withLock { if $0.generation == generation { $0.leftOut = (play, reason) } } }
        }
        // The span begins where the play began, so that the system's own record of the play,
        // dated by its start, falls in it.
        return [StateReading(
            kind: SpanRecord.unavailableKind, identifier: Self.identifier, value: Unavailable(reason: reason, bundleID: application),
            began: reading.began, bundleID: application
        )]
    }

    /// Counts the reads in which a way did not answer while it should have, and moves on to
    /// the next way after `silenceLimit` of them.
    private func checkHealth(of method: Method, answer: NowPlayingAnswer?, soundPlayers: Set<String>, generation: Int) async {
        let known = await knownPlayers()
        let shouldAnswer = !soundPlayers.isDisjoint(with: known)
        let next: Method?? = state.withLock { state in
            guard state.generation == generation else { return nil }
            if let answer, let bundleID = answer.bundleID {
                state.knownPlayers?.insert(bundleID)
                if let parent = answer.parentBundleID { state.knownPlayers?.insert(parent) }
            }
            guard shouldAnswer, answer?.bundleID == nil else {
                state.silentReads = 0
                return nil
            }
            state.silentReads += 1
            guard state.silentReads >= Self.silenceLimit else { return nil }
            state.silentReads = 0
            return .some(method == .helper ? .script : nil)
        }
        if case .some(let next) = next { give(up: method, for: next, reason: "no answer while an app played sound", generation: generation) }
    }

    private func knownPlayers() async -> Set<String> {
        if let known = state.withLock(\.knownPlayers) { return known }
        let known = await methods.knownPlayers()
        return state.withLock {
            $0.knownPlayers = $0.knownPlayers ?? known
            return $0.knownPlayers ?? known
        }
    }

    /// Stops using a way, for the rest of the app's run.
    private func give(up method: Method, for next: Method?, reason: String, generation: Int) {
        guard let (helper, announce) = state.withLock({ state -> ((any NowPlayingHelper)?, (@Sendable (Set<String>) -> Void)?)? in
            guard state.generation == generation, state.method == method else { return nil }
            state.generation += 1
            state.method = next
            state.answer = nil
            defer { state.helper = nil }
            return (state.helper, state.announce)
        }) else { return }
        helper?.stop()
        logger.error("Now playing: \(method.rawValue, privacy: .public) given up (\(reason, privacy: .public)); now \(next?.rawValue ?? "none", privacy: .public)")
        announce?(kinds)
    }

    private func startHelperIfDue() {
        let generation = state.withLock { state -> Int? in
            guard state.method == .helper, state.helper == nil, state.announce != nil else { return nil }
            state.generation += 1
            return state.generation
        }
        guard let generation else { return }
        let helper = methods.startHelper(
            { [weak self] answer in self?.take(answer, generation: generation) },
            { [weak self] status in self?.helperEnded(status: status, generation: generation) }
        )
        let stale = state.withLock { state -> (any NowPlayingHelper)? in
            // Ended or stopped while it started.
            guard state.generation == generation else { return helper }
            state.helper = helper
            return nil
        }
        stale?.stop()
        if helper == nil { give(up: .helper, for: .script, reason: "could not be started", generation: generation) }
    }

    private func take(_ answer: NowPlayingAnswer, generation: Int) {
        let announce = state.withLock { state -> (@Sendable (Set<String>) -> Void)? in
            guard state.generation == generation, state.method == .helper, state.announce != nil else { return nil }
            let changed = state.answer.map { !$0.isSameState(as: answer) } ?? true
            state.answer = answer
            return changed ? state.announce : nil
        }
        announce?([SpanRecord.nowPlayingKind])
    }

    private func helperEnded(status: Int32, generation: Int) {
        let retry = state.withLock { state -> Bool? in
            guard state.generation == generation else { return nil }
            state.generation += 1
            state.helper = nil
            state.answer = nil
            state.helperExits += 1
            // The fault status means a missing service that a new start cannot fix.
            if status == NowPlayingHelperProcess.faultStatus || state.helperExits >= Self.helperExitLimit {
                state.method = .script
                state.silentReads = 0
                return false
            }
            return true
        }
        guard let retry else { return }
        logger.error("Now playing: the helper ended with status \(status, privacy: .public)")
        if retry { startHelperIfDue() }
        state.withLock(\.announce)?(kinds)
    }
}

/// A running helper.
nonisolated protocol NowPlayingHelper: Sendable {
    func stop()
}

/// One answer of the system about what plays on this Mac, as the helper and the script both
/// write it: a JSON object (`Packages/NowPlayingHelper/`).
nonisolated struct NowPlayingAnswer: Sendable, Decodable, Equatable {
    var bundleID: String?
    var parentBundleID: String?
    var isPlaying = false
    var title: String?
    var artist: String?
    var album: String?
    var genre: String?
    var duration: Double?
    var mediaType: String?
    var storeIdentifier: String?
    var subscriptionIdentifier: String?
    var artistIdentifier: String?
    var albumIdentifier: String?
    var itemIdentifier: String?
    var artwork: Data?
    var artworkType: String?
    /// When the system last set what plays or how fast.
    var date: Date?
    /// Why nothing can be read, from a helper that ends.
    var fault: String?

    init(bundleID: String? = nil, isPlaying: Bool = false, title: String? = nil, artist: String? = nil) {
        self.bundleID = bundleID
        self.isPlaying = isPlaying
        self.title = title
        self.artist = artist
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
        parentBundleID = try container.decodeIfPresent(String.self, forKey: .parentBundleID)
        isPlaying = try container.decodeIfPresent(Bool.self, forKey: .isPlaying) ?? false
        title = try container.decodeIfPresent(String.self, forKey: .title)
        artist = try container.decodeIfPresent(String.self, forKey: .artist)
        album = try container.decodeIfPresent(String.self, forKey: .album)
        genre = try container.decodeIfPresent(String.self, forKey: .genre)
        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        mediaType = try container.decodeIfPresent(String.self, forKey: .mediaType)
        storeIdentifier = try container.decodeIfPresent(String.self, forKey: .storeIdentifier)
        subscriptionIdentifier = try container.decodeIfPresent(String.self, forKey: .subscriptionIdentifier)
        artistIdentifier = try container.decodeIfPresent(String.self, forKey: .artistIdentifier)
        albumIdentifier = try container.decodeIfPresent(String.self, forKey: .albumIdentifier)
        itemIdentifier = try container.decodeIfPresent(String.self, forKey: .itemIdentifier)
        artwork = try container.decodeIfPresent(String.self, forKey: .artwork).flatMap { Data(base64Encoded: $0) }
        artworkType = try container.decodeIfPresent(String.self, forKey: .artworkType)
        date = try container.decodeIfPresent(Double.self, forKey: .date).map(Date.init(timeIntervalSince1970:))
        fault = try container.decodeIfPresent(String.self, forKey: .fault)
    }

    private enum CodingKeys: String, CodingKey {
        case bundleID, parentBundleID, isPlaying, title, artist, album, genre, duration, mediaType, storeIdentifier
        case subscriptionIdentifier, artistIdentifier, albumIdentifier, itemIdentifier, artwork, artworkType, date, fault
    }

    /// An answer as it is written: one line of JSON.
    static func decoded(_ line: Data) -> NowPlayingAnswer? {
        try? JSONDecoder().decode(NowPlayingAnswer.self, from: line)
    }

    var value: NowPlayingValue? {
        guard let bundleID else { return nil }
        return NowPlayingValue(
            bundleID: bundleID, parentBundleID: parentBundleID, itemIdentifier: itemIdentifier, title: title, artist: artist,
            album: album, genre: genre, duration: duration, mediaType: mediaType, storeIdentifier: storeIdentifier,
            subscriptionIdentifier: subscriptionIdentifier, artistIdentifier: artistIdentifier, albumIdentifier: albumIdentifier
        )
    }

    /// Whether two answers are of one play of one item: the same app, the same item by the
    /// app's and the store's identifiers, title and artist, both playing.
    func isSamePlay(as other: NowPlayingAnswer) -> Bool {
        isPlaying && other.isPlaying && bundleID == other.bundleID && parentBundleID == other.parentBundleID
            && itemIdentifier == other.itemIdentifier && storeIdentifier == other.storeIdentifier && title == other.title && artist == other.artist
    }

    /// Whether two answers say the same: what plays and whether it plays. The time and the
    /// picture, which comes later than the item, are left out.
    func isSameState(as other: NowPlayingAnswer) -> Bool {
        isPlaying == other.isPlaying && value == other.value
    }

    /// The state this answer says holds. A play that began before `since` began then, as far
    /// as the app knows.
    func reading(method: NowPlayingSource.Method, since: Date) -> StateReading? {
        guard let value else { return nil }
        return StateReading(
            kind: SpanRecord.nowPlayingKind, identifier: storeIdentifier, value: value, began: date.map { max($0, since) },
            bundleID: value.applicationBundleID, artwork: artwork.map { Artwork(data: $0, type: artworkType) }, method: method.rawValue
        )
    }
}
