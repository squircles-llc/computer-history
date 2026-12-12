import Foundation

/// Everything the library holds about one moment: the frame that shows it with the text
/// read in it, the sound recorded then and what was said in it, every state that held
/// then, and what happened around it.
///
/// It is the one answer to "what was going on at this time", for the interface and for
/// any other reader, so they all see the same thing.
nonisolated struct MomentRecord: Sendable, Equatable {
    /// The frame that shows the moment, as the timeline shows it.
    struct Frame: Sendable, Equatable {
        let reference: FrameReference
        let displayID: UInt32
        /// The size of the recorded picture, in pixels.
        let pixelWidth: Int
        let pixelHeight: Int
        /// Whether its text was read, waits to be read, or could not be read.
        let textState: TextState
        /// The text recognized in it, also while it waits to be read again; `nil` until it was
        /// read or when none was found.
        let text: TextReading?
    }

    /// The text a window's app gave of it, from a span that held at the moment.
    struct WindowText: Sendable, Equatable {
        let span: SpanRecord
        let text: TextReading
        /// Whether reading the window stopped at a limit before the end.
        let isTruncated: Bool
    }

    /// A recorded track of sound that holds the moment.
    struct Sound: Sendable, Equatable {
        let id: Int64
        let track: SoundTrack
        let interval: DateInterval
        /// Whether what it holds at the moment was transcribed, waits to be, or could not be.
        let textState: TextState
    }

    /// Something said around the moment, from a span of kind `speech`.
    struct Speech: Sendable, Equatable {
        let span: SpanRecord
        /// The track it was heard on; `nil` when the track is of a kind this build does not know.
        let track: SoundTrack?
        let text: TextReading
    }

    /// The moment asked about.
    let date: Date
    /// `nil` when no frame was recorded on any display up to the moment or after it.
    let frame: Frame?
    /// Every span that held at the moment, the windows on screen among them, in order of
    /// start, then the interactions that the system reported within `surroundings`.
    let spans: [SpanRecord]
    let windowText: WindowText?
    /// The stretch around the moment whose events and markers are included.
    let surroundings: DateInterval
    /// The tracks of sound that hold the moment; empty when none was recorded then.
    let sounds: [Sound]
    /// What was said within `surroundings`, in order of start.
    let speech: [Speech]
    /// The site the window in front showed, when it was asked for its icon.
    let site: SiteRecord?
    /// The events within `surroundings`, in order.
    let events: [EventRecord]
    /// The times of the markers within `surroundings`.
    let markers: [Date]
    /// The devices of the spans and events that the system reported, by their rows.
    var devices: [Int64: DeviceRecord] = [:]

    /// The windows on screen at the moment, the one in front first.
    var windows: [(span: SpanRecord, value: WindowValue)] {
        spans.compactMap { span in
            guard span.kind == SpanRecord.windowKind,
                  let value = try? JSONDecoder().decode(WindowValue.self, from: Data(span.value.utf8)) else { return nil }
            return (span, value)
        }
        .sorted { $0.value.isFront && !$1.value.isFront }
    }

    /// The spans that say a source of data was not available at the moment.
    var unavailableSources: [SpanRecord] { spans.filter { $0.kind == SpanRecord.unavailableKind } }
}
