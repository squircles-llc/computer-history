import Foundation

/// The 32-bit weights of a model in one safetensors file, read where the file is mapped.
///
/// The format: the length of a header in 8 bytes, the header (JSON: for each tensor its type, shape and place), then the
/// tensors' bytes. The file's pages are the system's to drop and read again, so the weights are not the app's own memory.
///
/// Unchecked: the mapped data is never changed.
nonisolated struct ModelWeights: @unchecked Sendable {
    private struct Tensor: Decodable {
        let dtype: String
        let shape: [Int]
        let offsets: [Int]

        enum CodingKeys: String, CodingKey {
            case dtype, shape, offsets = "data_offsets"
        }
    }

    /// The whole file, mapped.
    private let data: NSData
    private let start: Int
    private let tensors: [String: Tensor]

    init(contentsOf url: URL) throws {
        data = try NSData(contentsOf: url, options: .alwaysMapped)
        guard data.length > 8 else { throw CocoaError(.fileReadCorruptFile) }
        let length = data.bytes.loadUnaligned(as: UInt64.self)
        guard length <= UInt64(data.length - 8) else { throw CocoaError(.fileReadCorruptFile) }
        start = 8 + Int(length)
        tensors = try JSONDecoder().decode([String: Tensor].self, from: data.subdata(with: NSRange(location: 8, length: Int(length))))
    }

    /// A tensor's values, row after row, which stay valid for as long as these weights are held.
    func values(_ name: String, shape: [Int]) throws -> UnsafePointer<Float> {
        let byteCount = shape.reduce(MemoryLayout<Float>.stride, *)
        guard let tensor = tensors[name], tensor.dtype == "F32", tensor.shape == shape, tensor.offsets.count == 2,
              tensor.offsets[0] >= 0, tensor.offsets[1] >= tensor.offsets[0], tensor.offsets[1] - tensor.offsets[0] == byteCount, tensor.offsets[1] <= data.length - start,
              (start + tensor.offsets[0]).isMultiple(of: MemoryLayout<Float>.alignment)
        else { throw CocoaError(.fileReadCorruptFile) }
        return (data.bytes + start + tensor.offsets[0]).assumingMemoryBound(to: Float.self)
    }
}
