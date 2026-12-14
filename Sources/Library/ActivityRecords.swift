import CoreGraphics
import Foundation

/// A state that held from one time to another: what kind of state, what it was about, and
/// its values as they were then.
nonisolated struct SpanRecord: Sendable, Equatable, Identifiable {
    /// The kind of span that says a source of data was not available, with the reason as
    /// its value. Where one covers a stretch, having no other rows there does not mean that
    /// nothing happened.
    static let unavailableKind = "unavailable"

    /// A recording rule, identified by a normalized app identifier. It applies to
    /// reports delivered later and is never itself an observation of the app.
    static let exclusionKind = "appExclusion"

    /// The kind of span that says a window was on screen. Its value is a `WindowValue`.
    static let windowKind = "window"

    /// The kind of span that says something was said in a recorded sound. Its identifier
    /// is the track it was heard on; its value is a `SpeechValue`.
    static let speechKind = "speech"

    /// Zero for a span not stored yet; the library then chooses the identifier.
    var id: Int64 = 0
    var kind: String
    var deviceID: Int64
    var startDate: Date
    /// `nil` while the state still holds.
    var endDate: Date?
    /// How far, in seconds, the true start and end may lie from the stored ones. Zero when
    /// the system announced the change; the polling interval when it was found by asking.
    var resolution: TimeInterval
    /// The system's identifier of what the span is about, when it has one. Names are part
    /// of the value: they change, the identifier does not.
    var identifier: String?
    /// The values as they were, as a JSON object with sorted keys.
    var value: String
    /// Which part of the app recorded it.
    var source: String
    /// What names the span outside the app (`LibraryLink.span`). It is made with the span and
    /// never changes, whatever becomes of the row's identifier in later versions of the library.
    /// It begins with the time it was made at, so that the index of spans by it grows at its end.
    var uuid = UUID.timeOrdered()

    var frontWindowValue: WindowValue? {
        guard kind == Self.windowKind,
              let value = try? JSONDecoder().decode(WindowValue.self, from: Data(self.value.utf8)), value.isFront else { return nil }
        return value
    }

    /// A span holds its start and excludes its end. After an interrupted run the
    /// break can start at its last picture. That instant belongs to the picture.
    /// Compare in the same units as the stored dates and the timeline ruler.
    func holds(_ date: Date, pictureAt pictureDate: Date?) -> Bool {
        let time = date.timeIntervalSince1970
        let start = startDate.timeIntervalSince1970
        guard start <= time, time < (endDate?.timeIntervalSince1970 ?? .infinity) else { return false }
        return time != start || pictureDate?.timeIntervalSince1970 != time || !ActivityController.isUnrecorded(self)
    }
}

/// Something that happened at one moment and has no duration.
nonisolated struct EventRecord: Sendable, Equatable, Identifiable {
    var id: Int64 = 0
    var kind: String
    var deviceID: Int64
    var date: Date
    var identifier: String?
    var value: String
    var source: String
}

/// When the activity log was last known to be writing, and how exactly that is known.
nonisolated struct ActivityCheckpoint: Sendable, Equatable {
    var date: Date
    var resolution: TimeInterval
}

/// The stretches in which the user paused recording on one Mac, as the log recorded them.
/// The time the app did not run is not among them.
nonisolated struct RecordingPauses: Sendable, Equatable {
    /// The pauses that ended, in order, none overlapping.
    var ended: [DateInterval] = []
    /// The start of the pause still going on, if there is one.
    var ongoingSince: Date?

    /// The pause that ended which holds `date`: from its start, up to and not including its end.
    func ended(holding date: Date) -> DateInterval? {
        ended.first { $0.start <= date && date < $0.end }
    }
}

/// The value of a window span: one window as it was on screen. A change in any of these
/// ends the span and begins another.
nonisolated struct WindowValue: Sendable, Codable, Equatable {
    var bundleID: String
    var applicationName: String
    /// `nil` when the window has no title or the system does not give it.
    var title: String?
    /// The address of the page shown, for a window in front that holds a web page.
    var url: String?
    /// The file the window shows, as the app names it, for a window in front.
    var document: String?
    /// The display that holds the middle of the window.
    var displayID: UInt32
    /// The other displays that part of the window is on, in rising order; `nil` when it is
    /// on one display only.
    var otherDisplayIDs: [UInt32]?
    /// The window's frame in global display coordinates: x, y, width, height.
    var frame: [Double]?
    /// Whether this is the window the user works in: the frontmost window of the
    /// frontmost app.
    var isFront: Bool

    /// `frame` as a rectangle.
    var bounds: CGRect? {
        guard let frame, frame.count == 4 else { return nil }
        return CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
    }
    /// The row of the reading that holds the window's description (`descriptionReading`). The
    /// library sets it when it stores the span.
    var reading: Int64?
}

nonisolated extension WindowValue {
    /// Older spans can name only the bundle. Losing the name must not lose
    /// the window, its document or the link to its reading.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try values.decode(String.self, forKey: .bundleID)
        applicationName = ApplicationAppearance.displayName(try values.decodeIfPresent(String.self, forKey: .applicationName)) ?? bundleID
        title = try values.decodeIfPresent(String.self, forKey: .title)
        url = try values.decodeIfPresent(String.self, forKey: .url)
        document = try values.decodeIfPresent(String.self, forKey: .document)
        displayID = try values.decode(UInt32.self, forKey: .displayID)
        otherDisplayIDs = try values.decodeIfPresent([UInt32].self, forKey: .otherDisplayIDs)
        frame = try values.decodeIfPresent([Double].self, forKey: .frame)
        isFront = try values.decode(Bool.self, forKey: .isFront)
        reading = try values.decodeIfPresent(Int64.self, forKey: .reading)
    }
}

/// A stretch of time during which one window was in front, read from its window span.
nonisolated struct FrontWindowRecord: Sendable, Identifiable, Equatable {
    let id: Int64
    let bundleID: String
    let appName: String
    let windowTitle: String?
    let url: String?
    let displayID: UInt32
    let startDate: Date
    /// `nil` while the window is still in front.
    let endDate: Date?
    /// Which part of the app recorded the span.
    let source: String
}

/// The value of a span of kind `windowContent`: the text of the window in front, as the
/// blocks it is made of, in order.
nonisolated struct WindowContentValue: Codable, Sendable, Equatable {
    var bundleID: String
    /// The row of the reading that holds the window's text. The library sets it when it
    /// stores the span with its text.
    var reading: Int64?
    /// How many elements of the accessibility tree were read.
    var elementCount: Int
    /// Whether the read ended at a limit, before the whole window was seen.
    var isTruncated: Bool?
}

/// The value of a span of kind `appFocus`: an app or a screen of the system that a device
/// reported in front. A device whose windows the app does not see has no window spans; this
/// is what its system says of what was in front.
nonisolated struct AppFocusValue: Sendable, Codable, Equatable {
    var bundleID: String
    var applicationVersion: String?
    var buildVersion: String?
    /// `App`, `Extension` or `SystemUI`, in the system's words.
    var focusType: String
    /// The display it was on, in the system's words: `MainDisplay`, `Continuity`, `Unknown`.
    var displayType: String?
    /// Why it came to the front or left it, as the system gives it.
    var launchReason: String?
    var transitionReason: String?
}

/// The value of a span of kind `nowPlaying`: what an app said it played, as the system's media
/// service passed it on. Every source of the span writes this one value: the app's own reading
/// on this Mac and the system's record of every device. A field that a source does not give is
/// left out; the span's `source` says which it was.
nonisolated struct NowPlayingValue: Sendable, Codable, Equatable {
    struct OutputDevice: Sendable, Codable, Equatable {
        /// `AirPlay`, `Bluetooth`, `CarPlay`, `BuiltIn`, `Wired` or `Unknown`.
        var type: String
        var identifier: String?
    }

    /// The process that the system says plays, such as `com.apple.Music`. For media in a web
    /// page it is the browser's media process, such as `com.apple.WebKit.GPU`.
    var bundleID: String
    /// The app that the process plays for, when the system names one.
    var parentBundleID: String?
    /// The app's own identifier of the item, which tells two plays of the same title apart.
    var itemIdentifier: String?
    var title: String?
    var artist: String?
    var album: String?
    var genre: String?
    /// In seconds.
    var duration: Double?
    var mediaType: String?
    var storeIdentifier: String?
    var subscriptionIdentifier: String?
    var artistIdentifier: String?
    var albumIdentifier: String?
    var outputDevices: [OutputDevice]?
    /// What names the item's picture (`Artwork.name`), which the library keeps once for all
    /// the spans that show it.
    var artwork: String?
    /// The row of the reading that holds the title, artist and album, so that search finds
    /// them. The library sets it when it stores the span.
    var reading: Int64?

    /// The app the user knows as the one that played.
    var applicationBundleID: String { parentBundleID ?? bundleID }

    /// Whether two values are of one item: the same app, and the same item of the store when
    /// both name one, else the same title and artist. The app, not the process: one reading
    /// can name the process that plays for a browser and another the browser itself.
    func isSameItem(as other: NowPlayingValue) -> Bool {
        guard applicationBundleID.caseInsensitiveCompare(other.applicationBundleID) == .orderedSame else { return false }
        if let storeIdentifier, let other = other.storeIdentifier { return storeIdentifier == other }
        return title == other.title && artist == other.artist
    }

    /// What played, said to the user: "Playing “A Song” by A Band".
    /// - Parameter appName: The name of an app by its bundle identifier.
    func summary(appName: (String) -> String) -> String {
        switch (title, artist) {
        case let (title?, artist?):
            String(localized: "Playing \(LocalizedText.quoted(title)) by \(artist)", comment: "What was playing at a moment: the title, quoted, and the artist.")
        case let (title?, nil): String(localized: "Playing \(LocalizedText.quoted(title))", comment: "What was playing at a moment: the title, quoted.")
        default: String(localized: "Playing in \(appName(applicationBundleID))", comment: "What was playing at a moment, when only the app that played it is known, by its name.")
        }
    }

    /// The title, artist and album as a reading, one to a line, so that search finds what
    /// played by them. `nil` when there are none.
    var descriptionReading: TextReading? {
        let lines = [title, artist, album].compactMap { $0?.replacingOccurrences(of: "\n", with: " ") }.filter { !$0.isEmpty }
        let text = lines.joined(separator: "\n").prefix(TextPassages.maximumLength)
        return text.isEmpty ? nil : TextReading(source: .nowPlaying, passages: [TextReading.Passage(part: .playing, text: String(text))])
    }
}

/// The value of a span of kind `focus`: a Focus that was on. The system gives no name of it.
nonisolated struct FocusValue: Sendable, Codable, Equatable {
    /// `Default` (Do Not Disturb), `Sleep`, `Work`, `Custom` and so on, in the system's words.
    var semanticType: String
    var semanticModeIdentifier: String?
    /// Whether it was turned on on this device (`Local`) or came from another (`Cloud`, `Paired`).
    var updateSource: String
    /// `UserAction`, `Scheduled` or `Automation`.
    var updateReason: String
}

/// The value of an event of kind `notification`: an app showed a notification.
nonisolated struct NotificationValue: Sendable, Codable, Equatable {
    var bundleID: String
    var usageType: Int
}

/// The value of a span or an event of kind `interaction`: a message received or sent, a
/// call, something asked to play, or another thing an app told the system the user did.
/// Who and when; never the text of a message.
nonisolated struct InteractionValue: Sendable, Codable, Equatable {
    struct Entity: Sendable, Codable, Equatable {
        /// What the entity is to the interaction: `sender`, `recipients`, `items` and so on.
        var role: String
        /// `Person`, `PersonHandle`, `MessageGroup`, `Message`, `MediaItem` and so on.
        var type: String?
        /// A phone number or address, the identifier of a contact, or an app's own identifier.
        var identifier: String?
        var name: String?
        var handleType: String?
        var label: String?
        var title: String?
        var artist: String?
        var mediaType: String?
    }

    /// The class of the intent, such as `INSendMessageIntent`.
    var type: String
    var domain: String?
    var bundleID: String?
    /// `received` or `sent`, for a message or a call.
    var direction: String?
    var status: Int?
    var groupIdentifier: String?
    var isGroup: Bool?
    var entities: [Entity]
}

nonisolated extension InteractionValue {
    /// The people the interaction was with, as the title names them: the sender of a message
    /// received, the recipients of one sent, the other side of a call; their handles where
    /// the system gave no person. Empty for anything else.
    var counterparts: [Entity] {
        func people(_ roles: [String], handles: [String]) -> [Entity] {
            let people = entities.filter { roles.contains($0.role) && ($0.name ?? $0.identifier) != nil }
            return people.isEmpty ? entities.filter { handles.contains($0.role) && ($0.name ?? $0.identifier) != nil } : people
        }
        switch type {
        case "INSendMessageIntent":
            if direction == "received" { return people(["sender"], handles: ["senderHandle"]) }
            if direction == "sent" { return people(["recipients"], handles: ["recipientHandles"]) }
            return []
        case "INStartCallIntent", "INStartAudioCallIntent", "INStartVideoCallIntent":
            return people(["contacts", "recipients"], handles: ["contactHandles", "recipientHandles"])
        default:
            return []
        }
    }

    /// The handles of the people the title names, as the library keeps handles
    /// (`interactionParticipant`): a phone number or address in any app, any other in its app.
    var counterpartHandles: [PersonHandle] {
        let roles: [String] = switch (type, direction) {
        case ("INSendMessageIntent", "received"): ["senderHandle"]
        case ("INSendMessageIntent", "sent"): ["recipientHandles"]
        case ("INStartCallIntent", _), ("INStartAudioCallIntent", _), ("INStartVideoCallIntent", _): ["contactHandles", "recipientHandles"]
        default: []
        }
        return entities.compactMap { roles.contains($0.role) ? Self.handle(of: $0, in: bundleID) : nil }
    }

    /// Every handle the interaction lists, as the library keeps them: the sender, the
    /// recipients and the other side of a call. The recipients of a message received hold
    /// the user's own handle.
    var participantHandles: [PersonHandle] {
        entities.compactMap { entity in
            ["senderHandle", "recipientHandles", "contactHandles"].contains(entity.role) ? Self.handle(of: entity, in: bundleID) : nil
        }
    }

    /// The names the record gives of the parties other than the user, and of its group: what
    /// a window that shows this conversation may be titled with.
    /// - Parameter own: The user's own handles (`Library.ownHandles()`).
    func partyNames(apartFrom own: Set<PersonHandle>) -> Set<String> {
        var names = Set<String>()
        for entity in entities {
            guard let name = entity.name else { continue }
            switch (entity.type, entity.role) {
            case ("MessageGroup", _), ("Person", "sender"), ("Person", "contacts"):
                names.insert(name)
            case ("Person", "recipients"):
                // The people a message was sent to. Of a message received, only the handles
                // tell the user from the others.
                if direction != "received" { names.insert(name) }
            case ("PersonHandle", "senderHandle"), ("PersonHandle", "recipientHandles"), ("PersonHandle", "contactHandles"):
                if let handle = Self.handle(of: entity, in: bundleID), !own.contains(handle) { names.insert(name) }
            default:
                break
            }
        }
        return names
    }

    private static func handle(of entity: Entity, in bundleID: String?) -> PersonHandle? {
        guard entity.type == "PersonHandle", let identifier = entity.identifier else { return nil }
        let isAnywhere = entity.handleType == "phone" || entity.handleType == "email"
        return PersonHandle(identifier: identifier, app: isAnywhere ? nil : bundleID?.lowercased())
    }

    /// The conversation the interaction is in, as the system named it; `nil` when it gave
    /// none, as for a message sent since the system stopped giving it.
    var conversationIdentifier: String? { groupIdentifier.flatMap { $0.isEmpty ? nil : $0 } }

    /// The roles of the entities that `title` and `groupName` read, besides the entity of
    /// type `MessageGroup`: what an interaction's label keeps (`Library.interactionLabel(of:)`).
    static let labelRoles: Set<String> = ["sender", "recipients", "contacts", "senderHandle", "recipientHandles", "contactHandles", "items"]

    /// Who and what, never more: the store holds no text of a message.
    var title: String {
        let names = counterparts.compactMap { $0.name ?? $0.identifier }
        let who = names.isEmpty ? nil : names.formatted(.list(type: .and))
        switch type {
        case "INSendMessageIntent":
            if direction == "received", let who { return String(localized: "Message from \(who)", comment: "A message the user received, from the people named, a list.") }
            if direction == "sent", let who { return String(localized: "Message to \(who)", comment: "A message the user sent, to the people named, a list.") }
            return String(localized: "Message", comment: "A message sent or received, when no one is named.")
        case "INStartCallIntent", "INStartAudioCallIntent", "INStartVideoCallIntent":
            guard let who else { return String(localized: "Call", comment: "A call, when no one is named.") }
            return switch direction {
            case "received": String(localized: "Call from \(who)", comment: "A call the user received, from the people named, a list.")
            case "sent": String(localized: "Call to \(who)", comment: "A call the user made, to the people named, a list.")
            default: String(localized: "Call with \(who)", comment: "A call with the people named, a list, when who made it is not known.")
            }
        case "INPlayMediaIntent":
            let title = entities.first { $0.role == "items" }?.title
            return title.map { String(localized: "Asked to play \(LocalizedText.quoted($0))", comment: "The user asked a device, such as by Siri, to play what is quoted.") }
                ?? String(localized: "Asked to play", comment: "The user asked a device, such as by Siri, to play something not named.")
        default:
            return type
        }
    }

    /// The title with the group the interaction was in, when it was in a named one: "Message
    /// from Sam in Family", "Message to Family", so that a group message is not taken for one
    /// with its sender alone.
    var titleWithGroup: String {
        guard let group = groupName, type == "INSendMessageIntent" else { return title }
        if direction == "sent" { return String(localized: "message.toGroup", defaultValue: "Message to \(group)", comment: "A message the user sent to a group, named by the group's name.") }
        let names = counterparts.compactMap { $0.name ?? $0.identifier }
        guard !names.isEmpty else { return String(localized: "message.inGroup", defaultValue: "Message in \(group)", comment: "A message in a group, named by the group's name, when no sender is named.") }
        return String(localized: "message.fromInGroup", defaultValue: "Message from \(names.formatted(.list(type: .and))) in \(group)", comment: "A message the user received in a group: the people it was from, a list, then the group's name.")
    }

    /// The title with the app the system named.
    /// - Parameter appName: The name of an app by its bundle identifier.
    func summary(appName: (String) -> String) -> String {
        guard let bundleID else { return title }
        return String(localized: "\(title) in \(appName(bundleID))", comment: "A message, call or request, such as “Message from Anna”, and the app it was in, by its name.")
    }

    /// Whether the interaction is a call.
    var isCall: Bool { ["INStartCallIntent", "INStartAudioCallIntent", "INStartVideoCallIntent"].contains(type) }

    /// The name of the group the interaction was in, when it was in a named one.
    var groupName: String? { entities.first { $0.type == "MessageGroup" }?.name }
}

/// A handle of a person as the system gave it in an interaction: a phone number or an
/// address, which holds in any app, or an app's own identifier of a user, which holds only in
/// that app.
nonisolated struct PersonHandle: Sendable, Hashable, Comparable, Codable {
    let identifier: String
    /// The bundle identifier of the app whose identifier it is, in lower case; `nil` for a
    /// phone number or an address.
    let app: String?

    static func < (lhs: PersonHandle, rhs: PersonHandle) -> Bool {
        (lhs.app ?? "", lhs.identifier) < (rhs.app ?? "", rhs.identifier)
    }
}

/// A handle the user had interactions with, as the library recorded it (`Library.personHandles()`).
nonisolated struct PersonHandleRecord: Sendable, Hashable {
    let handle: PersonHandle
    /// The name the system gave with the handle in its latest interaction that had one.
    let name: String?
    /// The latest interaction with the handle.
    let lastDate: Date
    /// The app of the latest interaction with the handle, as the system named it.
    let bundleID: String?
    /// The identifiers of the contacts the system gave with the handle, in order.
    let contacts: [String]
}

/// An interaction as search finds it: the span or event that holds it, with its value.
nonisolated struct InteractionRecord: Sendable, Equatable {
    enum Row: Sendable, Hashable {
        case span(Int64)
        case event(Int64)
    }

    let row: Row
    let deviceID: Int64
    let date: Date
    /// The end of a call whose length the system gave; `nil` for an interaction without one.
    let endDate: Date?
    let value: InteractionValue
}

nonisolated extension SpanRecord {
    static let appFocusKind = "appFocus"
    static let nowPlayingKind = "nowPlaying"
    static let focusKind = "focus"
    /// Also the kind of an event, for an interaction with no length given.
    static let interactionKind = "interaction"
}

nonisolated extension EventRecord {
    static let notificationKind = "notification"
}

/// A device that something in the library was recorded on or reported by.
///
/// A device is known by what the system gives that names it on every device of the account:
/// a Mac the app records on by its hardware identifier, another device by its messaging
/// identifier. The system's sync names a device's records by an identifier of their own,
/// which the device makes again at some updates and restores; each of those is an alias of
/// the device.
nonisolated struct DeviceRecord: Sendable, Equatable, Identifiable {
    /// An identifier that the system's sync gave the device, with what the sync said of it.
    struct Alias: Sendable, Equatable {
        let syncIdentifier: String
        /// `iPhone`, `iPad`, `MacDesktop`, `MacPortable`, `TV`, `Watch`, `HomePod`, `Vision`,
        /// in the system's words; `nil` when the system does not say.
        var platform: String?
        /// The build of the device's system when it had this identifier, as last read.
        var systemBuild: String?
        /// When the system last synced with the device under this identifier.
        var lastSyncDate: Date?
    }

    let id: Int64
    /// The identifier of its hardware, for a Mac the app recorded on.
    var identifier: String?
    /// The identifier that the system's messaging gives the device (`ids_device_identifier`),
    /// which stays when the sync's identifier changes.
    var messagingIdentifier: String?
    var model: String?
    /// The name the user gave it in Settings.
    var label: String?
    /// The sync's identifiers of the device, the most recently synced last.
    var aliases: [Alias] = []

    /// The sync's identifier the device has now, as far as is known.
    var syncIdentifier: String? { aliases.last?.syncIdentifier }
    var platform: String? { aliases.last { $0.platform != nil }?.platform }
    var systemBuild: String? { aliases.last { $0.systemBuild != nil }?.systemBuild }
}
