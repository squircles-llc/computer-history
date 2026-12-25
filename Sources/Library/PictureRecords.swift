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
    /// An earlier version of what finds pictures looked at the frame, or could not read it. It keeps the pictures that
    /// were found then, and is shown for them, until it is looked at again.
    case lookedAtByEarlierVersion = 3
}

/// What makes the stored pictures, in two parts that can change apart: what gives a picture its vector, and
/// what finds the pictures of a frame.
///
/// The vectors of one encoder can be ranked together, whatever found the pictures. So when only the finder changes, the
/// stored pictures stay, and those of each frame are replaced when it is looked at again. When the
/// encoder changes, the stored pictures go.
nonisolated struct PictureProvenance: Sendable {
    /// The image encoder, with the code that makes its input and stores its vectors.
    let vectors: Provenance
    /// The finder, with the code that decides which parts of a frame are pictures.
    let regions: Provenance
    /// Earlier provenances, as stored, whose vectors were shown to be the same as those of `vectors`.
    var sameVectors: Set<String> = []
    /// Earlier provenances, as stored, that were shown to find the same pictures as `regions`.
    var sameRegions: Set<String> = []

    func makesVectors(of stored: String?) -> Bool { stored.map { $0 == vectors.description || sameVectors.contains($0) } ?? false }
    func findsPictures(of stored: String?) -> Bool { stored.map { $0 == regions.description || sameRegions.contains($0) } ?? false }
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
