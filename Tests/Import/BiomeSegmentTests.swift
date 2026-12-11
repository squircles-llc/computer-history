import Foundation
import Testing
@testable import App

/// Reading a segment file of the Biome store, and a protobuf message.
struct BiomeSegmentTests {
    private let date = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func recordsAreReadWithTheirPlaceStateAndTime() throws {
        let records = [
            BiomeFixture.notification(from: "com.example.one", at: date),
            BiomeFixture.Record(body: Data(count: 21), dataVersion: 1, date: date.addingTimeInterval(1), isLive: false),
            BiomeFixture.notification(from: "com.example.three", at: date.addingTimeInterval(2)),
            BiomeFixture.Record(body: Data([8, 1, 16]), dataVersion: 1, date: date.addingTimeInterval(3), isIntact: false),
        ]
        let segment = try BiomeSegment(BiomeFixture.segment(records))
        #expect(segment.records.count == 4)
        #expect(segment.records.map(\.isLive) == [true, false, true, true])
        #expect(segment.records.map(\.isIntact) == [true, true, true, false])
        #expect(segment.records.map(\.date) == records.map(\.date))
        #expect(segment.records[0].body == records[0].body)
        #expect(segment.records[2].body == records[2].body)
        #expect(segment.records[0].dataVersion == 1)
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
        #expect(try BiomeSegment(data, from: 5).records.isEmpty)
        #expect(try BiomeSegment.recordCount(header: data.prefix(BiomeSegment.headerSize)) == 5)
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
        // An entry whose end lies outside the records.
        data = BiomeFixture.segment([record])
        data.replaceSubrange(data.count - 16..<data.count - 12, with: [255, 255, 255, 0])
        #expect(throws: BiomeFormatError("a record's end outside the records")) { try BiomeSegment(data) }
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
