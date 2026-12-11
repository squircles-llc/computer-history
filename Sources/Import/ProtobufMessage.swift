import Foundation

/// A protobuf message read into its fields, by their numbers, with nothing known of what
/// the fields mean. The whole message must parse to its last byte.
nonisolated struct ProtobufMessage: Sendable {
    enum Value: Sendable, Equatable {
        case varint(UInt64)
        case fixed64(UInt64)
        case fixed32(UInt32)
        case bytes(Data)
    }

    private var fields: [Int: [Value]] = [:]

    init(_ data: Data) throws(BiomeFormatError) {
        let bytes = [UInt8](data)
        var index = 0
        func varint() throws(BiomeFormatError) -> UInt64 {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.count, shift < 64 {
                let byte = bytes[index]
                index += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            throw BiomeFormatError("message cut short")
        }
        func fixed(_ count: Int) throws(BiomeFormatError) -> UInt64 {
            guard index + count <= bytes.count else { throw BiomeFormatError("message cut short") }
            defer { index += count }
            return bytes[index..<index + count].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        while index < bytes.count {
            let key = try varint()
            let number = Int(key >> 3)
            guard number > 0 else { throw BiomeFormatError("field number 0") }
            let value: Value
            switch key & 7 {
            case 0: value = .varint(try varint())
            case 1: value = .fixed64(try fixed(8))
            case 5: value = .fixed32(UInt32(try fixed(4)))
            case 2:
                let length = try varint()
                guard length <= UInt64(bytes.count - index) else { throw BiomeFormatError("message cut short") }
                value = .bytes(Data(bytes[index..<index + Int(length)]))
                index += Int(length)
            default: throw BiomeFormatError("wire type \(key & 7)")
            }
            fields[number, default: []].append(value)
        }
    }

    /// The last value of a field, as protobuf reads a field written more than once.
    private func value(_ number: Int) -> Value? { fields[number]?.last }

    func string(_ number: Int) throws(BiomeFormatError) -> String? {
        guard let value = value(number) else { return nil }
        guard case .bytes(let data) = value, let string = String(data: data, encoding: .utf8) else { throw BiomeFormatError("field \(number) is not text") }
        return string
    }

    func double(_ number: Int) throws(BiomeFormatError) -> Double? {
        guard let value = value(number) else { return nil }
        guard case .fixed64(let bits) = value else { throw BiomeFormatError("field \(number) is not a double") }
        return Double(bitPattern: bits)
    }

    func integer(_ number: Int) throws(BiomeFormatError) -> Int64? {
        guard let value = value(number) else { return nil }
        guard case .varint(let bits) = value else { throw BiomeFormatError("field \(number) is not an integer") }
        return Int64(bitPattern: bits)
    }

    func bool(_ number: Int) throws(BiomeFormatError) -> Bool? {
        try integer(number).map { $0 != 0 }
    }

    /// Every message written under a field, in order.
    func messages(_ number: Int) throws(BiomeFormatError) -> [ProtobufMessage] {
        var messages: [ProtobufMessage] = []
        for value in fields[number] ?? [] {
            guard case .bytes(let data) = value else { throw BiomeFormatError("field \(number) is not a message") }
            messages.append(try ProtobufMessage(data))
        }
        return messages
    }

    /// A field that every record of the kind carries.
    func required<T>(_ number: Int, _ read: (Int) throws(BiomeFormatError) -> T?) throws(BiomeFormatError) -> T {
        guard let value = try read(number) else { throw BiomeFormatError("field \(number) is missing") }
        return value
    }
}

/// What in a file of the Biome store is not as this build knows it: the store's version,
/// a record's data version, a field, a value, a date. A stream that meets one is read no
/// further, so that nothing is stored from a format that may mean something else.
nonisolated struct BiomeFormatError: Error, Equatable, Sendable {
    /// What differed, with numbers and field names only, never a value of the record.
    let detail: String

    init(_ detail: String) {
        self.detail = detail
    }
}
