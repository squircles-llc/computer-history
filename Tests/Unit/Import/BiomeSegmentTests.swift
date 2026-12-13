import Foundation
import Testing
@testable import App

/// Reading a segment file of the Biome store, and a protobuf message.
struct BiomeSegmentTests {
    private let date = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func recordsAreReadWithTheirPlaceStateAndTime() throws {
        let records = [
            BiomeFixture.notification(from: "com.example.one", at: date),
            BiomeFixture.Record(body: Data(count: 21), dataVersion: 1, date: date.addingTimeInterval(1), state: .removed),
            BiomeFixture.notification(from: "com.example.three", at: date.addingTimeInterval(2)),
            BiomeFixture.Record(body: Data([8, 1, 16]), dataVersion: 1, date: date.addingTimeInterval(3), isIntact: false),
        ]
        let segment = try BiomeSegment(BiomeFixture.segment(records))
        #expect(segment.records.count == 4)
        #expect(segment.records.map(\.index) == [0, 1, 2, 3])
        #expect(segment.records.map(\.state) == [.written, .removed, .written, .written])
        #expect(segment.records.map(\.isIntact) == [true, true, true, false])
        #expect(segment.records.map(\.date) == records.map(\.date))
        #expect(segment.records[0].body == records[0].body)
        #expect(segment.records[2].body == records[2].body)
        #expect(segment.records[0].dataVersion == 1)
        #expect(segment.readCount == 4)
        #expect(!segment.isClosed)
        // Each record begins at a multiple of 4 bytes, after the one before it.
        #expect(segment.records[0].offset == 0)
        #expect(segment.records.allSatisfy { $0.offset % 4 == 0 })
        #expect(segment.records[2].offset >= segment.records[1].offset + segment.records[1].length)
    }

    @Test func recordsBeforeTheFirstWantedAreNotRead() throws {
        let records = (0..<5).map { BiomeFixture.notification(from: "com.example.\($0)", at: date.addingTimeInterval(Double($0))) }
        let data = BiomeFixture.segment(records)
        let all = try BiomeSegment(data)
        let rest = try BiomeSegment(data, from: 3)
        #expect(rest.records.map(\.offset) == all.records.suffix(2).map(\.offset))
        #expect(rest.records.map(\.body) == records.suffix(2).map(\.body))
        #expect(rest.readCount == 5)
        #expect(try BiomeSegment(data, from: 5).records.isEmpty)
        #expect(try BiomeSegment.recordCount(header: data.prefix(BiomeSegment.headerSize)) == 5)
    }

    /// A full file ends with an entry that has no record: every file the system filled, of
    /// every stream that had more than one.
    @Test func aFullFileEndsWithItsClosingEntry() throws {
        let records = (0..<3).map { BiomeFixture.notification(from: "com.example.\($0)", at: date.addingTimeInterval(Double($0))) }
        let data = BiomeFixture.segment(records, isClosed: true)
        #expect(try BiomeSegment.recordCount(header: data) == 4)
        for mayGrow in [false, true] {
            let segment = try BiomeSegment(data, mayGrow: mayGrow)
            #expect(segment.records.map(\.body) == records.map(\.body))
            #expect(segment.isClosed)
            #expect(segment.readCount == 4)
        }
        // Read on from a place before it.
        let rest = try BiomeSegment(data, from: 2)
        #expect(rest.records.map(\.index) == [2])
        #expect(rest.readCount == 4)
        #expect(try BiomeSegment(data, from: 4).records.isEmpty)
    }

    /// The last entry of the newest file may be one the system is adding: it is left for a
    /// later reading. Anywhere else, a record left being written was given up.
    @Test func aRecordBeingWrittenIsLeftUntilItIsWritten() throws {
        var records = (0..<3).map { BiomeFixture.notification(from: "com.example.\($0)", at: date.addingTimeInterval(Double($0))) }
        records[2].state = .writing
        let open = try BiomeSegment(BiomeFixture.segment(records), mayGrow: true)
        #expect(open.records.map(\.index) == [0, 1])
        #expect(open.readCount == 2)
        // In a file the system no longer adds to, or with an entry after it.
        #expect(try BiomeSegment(BiomeFixture.segment(records)).records.map(\.state) == [.written, .written, .writing])
        #expect(try BiomeSegment(BiomeFixture.segment(records, isClosed: true), mayGrow: true).records.map(\.state) == [.written, .written, .writing])
        records[1].state = .writing
        records[2].state = .written
        let given = try BiomeSegment(BiomeFixture.segment(records), mayGrow: true)
        #expect(given.records.map(\.state) == [.written, .writing, .written])
        #expect(given.readCount == 3)

        // The header counts an entry whose bytes are not there yet.
        var data = BiomeFixture.segment(records)
        data.replaceSubrange(data.count - 48..<data.count - 32, with: Data(count: 16))
        let counted = try BiomeSegment(data, mayGrow: true)
        #expect(counted.readCount == 2)
        #expect(throws: BiomeFormatError("a record's end outside the records")) { try BiomeSegment(data) }
    }

    @Test func aFileThatIsNotASegmentOfTheKnownVersionIsRefused() {
        let record = BiomeFixture.notification(from: "com.example", at: date)
        #expect(throws: BiomeFormatError("store version 11")) { try BiomeSegment(BiomeFixture.segment([record], storeVersion: 11)) }
        #expect(throws: BiomeFormatError("no SEGB header")) { try BiomeSegment(Data(count: 64)) }
        #expect(throws: BiomeFormatError("no SEGB header")) { try BiomeSegment(Data("SEGB".utf8)) }
        // More entries than the file has room for.
        var data = BiomeFixture.segment([record])
        data.replaceSubrange(4..<8, with: [255, 255, 0, 0])
        #expect(throws: BiomeFormatError("more entries than the file holds")) { try BiomeSegment(data) }
        // An entry whose end lies outside the records, in a file the system may add to as in one it does not.
        let two = BiomeFixture.segment([record, record])
        for mayGrow in [false, true] {
            data = two
            data.replaceSubrange(data.count - 16..<data.count - 12, with: [255, 255, 255, 0])
            #expect(throws: BiomeFormatError("a record's end outside the records")) { try BiomeSegment(data, mayGrow: mayGrow) }
            // A state the system has never written.
            data = two
            data.replaceSubrange(data.count - 12..<data.count - 8, with: [2, 0, 0, 0])
            #expect(throws: BiomeFormatError("entry state 2")) { try BiomeSegment(data, mayGrow: mayGrow) }
        }
        // A closing entry with an entry after it.
        data = two
        data.replaceSubrange(data.count - 16..<data.count - 8, with: [0, 0, 0, 0, 4, 0, 0, 0])
        #expect(throws: BiomeFormatError("a closing entry before the last")) { try BiomeSegment(data, mayGrow: true) }
    }

    @Test func aMessageIsReadByItsFieldNumbers() throws {
        let data = ProtobufWriter.message {
            $0.string(1, "text")
            $0.integer(2, 7)
            $0.double(3, 1.5)
            $0.bool(4, true)
            $0.message(5) { $0.string(1, "inner") }
            $0.message(5) { $0.string(1, "second") }
            $0.integer(99, 1)
        }
        let message = try ProtobufMessage(data)
        #expect(try message.string(1) == "text")
        #expect(try message.integer(2) == 7)
        #expect(try message.double(3) == 1.5)
        #expect(try message.bool(4) == true)
        #expect(try message.messages(5).map { try $0.string(1) } == ["inner", "second"])
        #expect(try message.string(6) == nil)
        // A field of another type than the one known, and a message cut short.
        #expect(throws: BiomeFormatError("field 2 is not text")) { try message.string(2) }
        #expect(throws: BiomeFormatError("field 1 is not a double")) { try message.double(1) }
        #expect(throws: BiomeFormatError("field 6 is missing")) { try message.required(6, message.string) }
        #expect(throws: BiomeFormatError("message cut short")) { try ProtobufMessage(data.dropLast(1)) }
    }
}
