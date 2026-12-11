import Foundation

/// A state that held from one time to another: what kind of state, what it was about, and
/// its values as they were then.
nonisolated struct SpanRecord: Sendable, Equatable, Identifiable {
    /// The kind of span that says a source of data was not available, with the reason as
    /// its value. Where one covers a stretch, having no other rows there does not mean that
    /// nothing happened.
    static let unavailableKind = "unavailable"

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
    var displayID: UInt32
    /// The window's frame in global display coordinates: x, y, width, height.
    var frame: [Double]?
    /// Whether this is the window the user works in: the frontmost window of the
    /// frontmost app.
    var isFront: Bool
    /// The row of the reading that holds the window's description (`descriptionReading`). The
    /// library sets it when it stores the span.
    var reading: Int64?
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
