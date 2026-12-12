import Foundation

/// A run of records of one file of an outside source, as what they say, for the library to
/// store in one change with the file's new place.
nonisolated struct ImportBatch: Sendable {
    struct Record: Sendable {
        /// Where the record stands in its file and how long it is: with the file, what
        /// names the record.
        let offset: Int
        let length: Int
        let fact: ImportedFact
    }

    struct Outcome: Sendable, Equatable {
        /// The spans and events made.
        var rowCount = 0
        /// The records that reported what another device's record had already made a row of.
        var joinedCount = 0
        /// The records of a play that the app recorded itself, of which no row is made.
        var recordedCount = 0
        /// The records of a play that the app left out, for a private window, of which no row is made.
        var leftOutCount = 0
    }

    /// A fact names a kind that the library does not keep as it asks.
    struct UnknownKind: Error {
        let kind: String
    }

    /// The source of the rows, which names the stream.
    let source: String
    /// The folder of the store the file is in, which says where its records came from:
    /// `local`, or `remote/` and the identifier of the device that sent them.
    let folder: String
    /// The file's name.
    let segment: String
    /// The row of the device that the file's records are of.
    let deviceID: Int64
    /// How many records of the file are read once the batch is stored.
    let recordCount: Int
    var records: [Record]
    /// The pauses that ended of the recording on the device, when the device is the Mac the
    /// library is on: nothing the records make holds within one.
    var pauses: [DateInterval] = []
    /// A state ends when its source is first turned off, even if reported later.
    var turnedOff: [DateInterval] = []
}

/// A device whose activity the system reported, with what the library holds of it.
nonisolated struct ReportedDevice: Sendable, Equatable {
    let device: DeviceRecord
    /// From the first to the last moment of what is kept.
    let interval: DateInterval
    let recordCount: Int
    /// The apps most often in front on it, by their identifiers, most often first.
    let applications: [String]
}

nonisolated extension SpanRecord {
    /// Whether the system reported it, from its own store, and the app did not record it.
    var isImported: Bool { source.hasPrefix(BiomeStream.sourcePrefix) }
}

nonisolated extension EventRecord {
    var isImported: Bool { source.hasPrefix(BiomeStream.sourcePrefix) }
}
