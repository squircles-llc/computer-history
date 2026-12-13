import Foundation
import SQLite3
import zlib
@testable import App

/// For a synthetic store with all of its recording rules already written.
nonisolated struct ReadyImportLog: ImportLog {
    let isReadyForImport = true
}

/// A protobuf message that a test writes field by field.
struct ProtobufWriter {
    private(set) var data = Data()

    private mutating func varint(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    mutating func integer(_ number: Int, _ value: Int64?) {
        guard let value else { return }
        varint(UInt64(number) << 3)
        varint(UInt64(bitPattern: value))
    }

    mutating func bool(_ number: Int, _ value: Bool?) {
        integer(number, value.map { $0 ? 1 : 0 })
    }

    mutating func double(_ number: Int, _ value: Double?) {
        guard let value else { return }
        varint(UInt64(number) << 3 | 1)
        withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func bytes(_ number: Int, _ value: Data?) {
        guard let value else { return }
        varint(UInt64(number) << 3 | 2)
        varint(UInt64(value.count))
        data.append(value)
    }

    mutating func string(_ number: Int, _ value: String?) {
        bytes(number, value.map { Data($0.utf8) })
    }

    mutating func message(_ number: Int, _ write: (inout ProtobufWriter) -> Void) {
        var writer = ProtobufWriter()
        write(&writer)
        bytes(number, writer.data)
    }

    static func message(_ write: (inout ProtobufWriter) -> Void) -> Data {
        var writer = ProtobufWriter()
        write(&writer)
        return writer.data
    }
}

/// A Biome store that a test writes: segment files of made-up records in the layout that
/// `BiomeSegment` documents, and the sync database's table of devices.
struct BiomeFixture {
    struct Record {
        var body: Data
        var dataVersion: UInt32
        /// The time of the record's entry.
        var date: Date
        /// A record `writing` has its entry and none of its bytes yet; one `removed` is zeroed
        /// in place.
        var state = BiomeSegment.State.written
        /// Whether the body is the one its checksum was made of: not so for a record the
        /// system zeroed without changing its state.
        var isIntact = true
    }

    let store: BiomeStore

    init(directory: URL) {
        store = BiomeStore(directory: directory)
    }

    /// The time every segment says it was made, so that a file written again with as many
    /// entries begins with the same bytes, as the system's own does.
    static let madeDate = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// - Parameter isClosed: Whether the file ends with the entry the system adds when the
    ///   next record does not fit.
    static func segment(_ records: [Record], storeVersion: UInt32 = BiomeSegment.storeVersion, isClosed: Bool = false) -> Data {
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var data = Data("SEGB".utf8) + bytes(UInt32(records.count + (isClosed ? 1 : 0))) + bytes(madeDate.timeIntervalSinceReferenceDate.bitPattern)
        // The system counts in the header the records it removed, and the last of them.
        let removed = records.indices.filter { records[$0].state == .removed }
        data += bytes(storeVersion) + bytes(removed.last.map(UInt32.init) ?? .max) + bytes(UInt32(removed.count)) + bytes(UInt32(0))
        var entries: [Data] = []
        for record in records {
            while (data.count - BiomeSegment.headerSize) % 4 != 0 { data.append(0) }
            let sum = record.body.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
            switch record.state {
            case .writing:
                // The place is kept; nothing is written in it yet.
                data += Data(count: 8 + record.body.count)
            case .written where record.isIntact:
                data += bytes(UInt32(truncatingIfNeeded: sum)) + bytes(record.dataVersion) + record.body
            default:
                // The checksum and data version stay; the body is zeroed.
                data += bytes(UInt32(truncatingIfNeeded: sum)) + bytes(record.dataVersion) + Data(count: record.body.count)
            }
            entries.append(
                bytes(UInt32(data.count - BiomeSegment.headerSize)) + bytes(record.state.rawValue) + bytes(record.date.timeIntervalSinceReferenceDate.bitPattern)
            )
        }
        if isClosed {
            entries.append(bytes(UInt32(0)) + bytes(BiomeSegment.State.closed.rawValue) + bytes((records.last?.date ?? madeDate).timeIntervalSinceReferenceDate.bitPattern))
        }
        // The system makes a segment at its full size, with zeros between the records and the entries.
        data += Data(count: 64)
        for entry in entries.reversed() { data += entry }
        return data
    }

    /// Writes a segment of a stream: this Mac's, or with `device` another device's.
    func write(
        _ records: [Record], to stream: BiomeStream, device: String? = nil, segment name: String = "700000000000000",
        storeVersion: UInt32 = BiomeSegment.storeVersion, isClosed: Bool = false
    ) throws {
        guard let directory = store.directory else { return }
        let folder = directory.appending(path: "streams/restricted/\(stream.rawValue)/\(device.map { "remote/\($0)" } ?? "local")")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.segment(records, storeVersion: storeVersion, isClosed: isClosed).write(to: folder.appending(path: name))
    }

    /// A row of the sync database's table of devices.
    struct Peer {
        var identifier: String
        var isThisDevice = false
        var platform: Int
        var build: String
        var messagingIdentifier: String? = nil
        var lastSync: Date? = nil
    }

    /// Writes the sync database with its table of devices.
    func writePeers(_ peers: [Peer]) throws {
        guard let directory = store.directory else { return }
        let folder = directory.appending(path: "sync")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "sync.db")
        try? FileManager.default.removeItem(at: url)
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open(url.path(percentEncoded: false), &database) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        var sql = """
            CREATE TABLE DevicePeer (id INTEGER PRIMARY KEY, device_identifier STRING NOT NULL, name STRING, model STRING, platform INTEGER, \
            me BOOLEAN, last_sync_date INTEGER, protocol_version INTEGER, ids_device_identifier STRING);
            """
        for peer in peers {
            let messaging = peer.messagingIdentifier.map { "'\($0)'" } ?? "''"
            let lastSync = peer.lastSync.map { "\($0.timeIntervalSince1970)" } ?? "NULL"
            sql += """
                INSERT INTO DevicePeer (device_identifier, name, model, platform, me, last_sync_date, protocol_version, ids_device_identifier) \
                VALUES ('\(peer.identifier)', '', '\(peer.build)', \(peer.platform), \(peer.isThisDevice ? 1 : 0), \(lastSync), 5, \(messaging));
                """
        }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    // MARK: Records

    static func appInFocus(_ bundleID: String, starting: Bool, at date: Date, type: Int64 = 1, version: UInt32 = 10) -> Record {
        Record(
            body: ProtobufWriter.message {
                $0.string(1, "com.apple.SpringBoard.transitionReason.homescreen")
                $0.integer(2, type)
                $0.bool(3, starting)
                $0.double(4, date.timeIntervalSinceReferenceDate)
                $0.string(6, bundleID)
                $0.string(9, "1.2")
                $0.integer(13, 1)
            },
            dataVersion: version, date: date
        )
    }

    static func nowPlaying(_ title: String?, state: Int64, bundleID: String = "com.apple.Music", storeIdentifier: String? = "1440857781", at date: Date) -> Record {
        Record(
            body: ProtobufWriter.message {
                $0.string(1, UUID().uuidString)
                $0.double(2, date.timeIntervalSinceReferenceDate)
                $0.integer(3, state)
                $0.string(4, "An Album")
                $0.string(5, "An Artist")
                $0.integer(6, 215)
                $0.string(8, title)
                $0.string(11, storeIdentifier)
                $0.message(14) {
                    $0.integer(1, 2)
                    $0.string(3, "AA:BB:CC:DD:EE:FF")
                }
                $0.string(15, bundleID)
            },
            dataVersion: 1, date: date
        )
    }

    static func focus(_ mode: String, starting: Bool, semanticType: Int64 = 6, at date: Date, version: UInt32 = 2) -> Record {
        Record(
            body: ProtobufWriter.message {
                $0.string(1, mode)
                $0.bool(2, starting)
                $0.integer(3, 1)
                $0.integer(4, semanticType)
                $0.integer(5, 1)
                $0.string(6, "com.apple.focus.work")
            },
            dataVersion: version, date: date
        )
    }

    static func notification(from bundleID: String, identifier: String = UUID().uuidString, at date: Date) -> Record {
        Record(
            body: ProtobufWriter.message {
                $0.string(1, UUID().uuidString)
                $0.double(2, date.timeIntervalSinceReferenceDate)
                $0.integer(3, 1)
                $0.string(4, bundleID)
                $0.string(5, identifier)
            },
            dataVersion: 1, date: date
        )
    }

    /// A message received or sent, or with `duration` a call. Each device writes the
    /// interaction under an identifier of its own; the message's identifier is the same.
    static func interaction(
        type: String = "INSendMessageIntent", message: String? = nil, contentHash: Int64? = nil, direction: Int64 = 1,
        sender: String = "Alex Example", handle: String = "+15555550100", duration: Double? = nil, app: String? = "com.apple.MobileSMS",
        at date: Date, writtenAt written: Date? = nil
    ) -> Record {
        Record(
            body: ProtobufWriter.message {
                $0.message(1) {
                    $0.string(1, UUID().uuidString)
                    $0.string(2, type)
                    $0.string(3, "Messages")
                    $0.string(4, app)
                    $0.integer(5, 4)
                    $0.integer(6, direction)
                    $0.double(8, date.timeIntervalSince1970)
                    $0.double(9, duration)
                    $0.string(11, #"{"isGroup":false}"#)
                    $0.integer(15, contentHash)
                }
                $0.message(2) {
                    $0.string(1, "senderHandle")
                    $0.message(2) {
                        $0.string(1, handle)
                        $0.string(2, "PersonHandle")
                        $0.string(4, #"{"type":"phoneNumber","label":"mobile","value":"\#(handle)"}"#)
                    }
                }
                $0.message(2) {
                    $0.string(1, "sender")
                    $0.message(2) {
                        $0.string(1, "0F0F0F0F-0000-0000-0000-000000000001:ABPerson")
                        $0.string(2, "Person")
                        $0.string(4, #"{"name":"\#(sender)","body":"never kept"}"#)
                    }
                }
                if let message {
                    $0.message(2) {
                        $0.string(1, "sentMessages")
                        $0.message(2) {
                            $0.string(1, message)
                            $0.string(2, "Message")
                        }
                    }
                }
            },
            dataVersion: 0, date: written ?? date
        )
    }
}
