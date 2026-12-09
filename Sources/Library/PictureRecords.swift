import CoreGraphics
import Foundation

/// What is known about the pictures of a frame.
nonisolated enum FramePictureState: Int64, Sendable {
    /// Nobody has looked for pictures in the frame yet: it waits, or it was passed over.
    case notLookedAt = 0
    /// The frame was looked at. It has the pictures that were found.
    case lookedAt = 1
    /// The frame's image cannot be had, so there is nothing to look at.
    case unreadable = 2
}

/// A picture as a frame shows it, on its way into the library.
nonisolated struct FramePicture: Sendable {
    /// Tells the picture apart from every other.
    let hash: Data
    /// The picture's vector as stored, or `nil` when the library holds the picture already.
    let vector: Data?
    /// Where the frame shows it: a unit rectangle with a top-left origin.
    let box: CGRect

    /// A unit rectangle as four little-endian `UInt16` (x, y, width, height over 65535).
    static func packed(_ box: CGRect) -> Data {
        var data = Data(capacity: 8)
        for value in [box.minX, box.minY, box.width, box.height] {
            let scaled = UInt16((min(max(value, 0), 1) * 65535).rounded())
            withUnsafeBytes(of: scaled.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func unpacked(_ data: Data) -> CGRect {
        guard data.count == 8 else { return .null }
        let values = data.withUnsafeBytes { buffer in
            (0..<4).map { CGFloat(UInt16(littleEndian: buffer.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self))) / 65535 }
        }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }
}

/// A frame that shows a picture, and where.
nonisolated struct PictureAppearance: Sendable {
    let frame: FrameReference
    /// A unit rectangle with a top-left origin. The whole frame when the picture is the screen itself.
    let box: CGRect
}

/// A stored picture compared with a query.
nonisolated struct PictureMatch: Sendable {
    let pictureID: Int64
    /// The cosine of the picture's vector and the query's.
    let cosine: Float
    /// The model's own probability that the picture and the query belong together.
    let probability: Float
    /// The frames that show the picture, the latest first.
    let appearances: [PictureAppearance]
}
