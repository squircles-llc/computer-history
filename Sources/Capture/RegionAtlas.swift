import CoreGraphics
import CoreVideo
import Foundation

/// Regions of a frame copied side by side into one picture, so that one request to Vision reads
/// them all: a texture atlas. A request costs Vision a few runs of its text detector however
/// small the picture (`TextRecognizer.detectorInferences(width:height:)`), so many small regions
/// read one by one cost several times what they cost read together.
///
/// The regions are packed in shelves, tallest first, each into the first shelf with room for
/// it: first fit decreasing height (Coffman, Garey, Johnson and Tarjan, "Performance bounds for
/// level-oriented two-dimensional packing algorithms", 1980), over as many atlases as it takes.
/// Regions stand `gutter` pixels apart, each on its own background, so that Vision does not join
/// the text of two regions into one line, and each keeps the pixels around its text that it was
/// cut with.
nonisolated struct RegionAtlas: Sendable {
    /// A region of the frame and where it stands in the atlas, both in pixels with a top-left
    /// origin, on even pixels, so that the samples of color of a 4:2:0 frame are copied whole.
    struct Placement: Equatable, Sendable {
        /// Which of the regions given it is.
        let index: Int
        let region: CGRect
        let origin: CGPoint
    }

    /// The longest side of an atlas: the longest side of a picture Vision reads well whole.
    static let sideLimit = RecognitionTiles.sideLimit
    /// How far apart regions stand, in pixels: more than Vision leaves between two words of one
    /// line for text up to 50 pixels high (`TextRecognizer.joinGap` of its heights, 2.5). A line
    /// read across it is read again apart (`TextRecognizer`).
    static let gutter = 128

    let placements: [Placement]
    let pixelWidth: Int
    let pixelHeight: Int

    /// The atlases that hold `regions`, each at most `sideLimit` a side. A region longer than
    /// `sideLimit` a side once on even pixels is in none: it is read in tiles of its own.
    static func atlases(of regions: [CGRect]) -> [RegionAtlas] {
        struct Shelf {
            let atlas: Int
            let top: Int
            var end: Int
        }
        var placements: [[Placement]] = []
        var shelves: [Shelf] = []
        // Where each atlas's shelves end, down from its top.
        var bottoms: [Int] = []
        let tallestFirst = regions.indices.map { (index: $0, region: regions[$0].evenPixels) }.sorted { $0.region.height > $1.region.height }
        for (index, region) in tallestFirst where Int(region.width) <= sideLimit && Int(region.height) <= sideLimit {
            let width = Int(region.width), height = Int(region.height)
            // A shelf is as tall as its first region, the tallest on it.
            if let shelf = shelves.indices.first(where: { shelves[$0].end + gutter + width <= sideLimit }) {
                let x = shelves[shelf].end + gutter
                placements[shelves[shelf].atlas].append(Placement(index: index, region: region, origin: CGPoint(x: x, y: shelves[shelf].top)))
                shelves[shelf].end = x + width
                continue
            }
            // A new shelf, in the first atlas with room below its shelves, or in a new atlas.
            let atlas: Int
            if let roomy = bottoms.indices.first(where: { bottoms[$0] + gutter + height <= sideLimit }) {
                atlas = roomy
            } else {
                placements.append([])
                bottoms.append(-gutter)
                atlas = bottoms.count - 1
            }
            let top = bottoms[atlas] + gutter
            placements[atlas].append(Placement(index: index, region: region, origin: CGPoint(x: 0, y: top)))
            shelves.append(Shelf(atlas: atlas, top: top, end: width))
            bottoms[atlas] = top + height
        }
        return placements.map { placements in
            RegionAtlas(
                placements: placements,
                pixelWidth: Int(placements.map { $0.origin.x + $0.region.width }.max()!),
                pixelHeight: Int(placements.map { $0.origin.y + $0.region.height }.max()!)
            )
        }
    }

    /// The atlas's picture, made of `frame`'s pixels, in its pixel format (BGRA or bi-planar
    /// 4:2:0) and with its color attachments. `nil` when
    /// the frame's pixels cannot be looked at or a buffer cannot be made.
    func picture(of frame: CVPixelBuffer) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, pixelWidth, pixelHeight, CVPixelBufferGetPixelFormatType(frame), attributes, &made) == kCVReturnSuccess,
              let picture = made,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard CVPixelBufferLockBaseAddress(picture, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(picture, []) }
        guard let from = PixelPlane.planes(of: frame), let to = PixelPlane.planes(of: picture), from.count == to.count else { return nil }
        CVBufferPropagateAttachments(frame, picture)
        for (source, destination) in zip(from, to) {
            // The gutter around each region is the region's own background: the sample its edge
            // holds most. A page read beside a strip of another brightness is read worse: a dark
            // region's line next to white was misread where the same line read in its frame was not.
            let backgrounds = placements.map { Self.background(of: $0.region, in: source) }
            fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight), in: destination, with: Self.mostCommon(backgrounds))
            for (placement, background) in zip(placements, backgrounds) {
                let half = Double(Self.gutter / 2)
                fill(CGRect(origin: placement.origin, size: placement.region.size).insetBy(dx: -half, dy: -half), in: destination, with: background)
            }
            for placement in placements {
                let sourceX = Int(placement.region.minX) / source.across, sourceY = Int(placement.region.minY) / source.down
                let originX = Int(placement.origin.x) / destination.across, originY = Int(placement.origin.y) / destination.down
                let samples = min(Int(placement.region.width) / source.across, source.width - sourceX, destination.width - originX)
                let rows = min(Int(placement.region.height) / source.down, source.height - sourceY, destination.height - originY)
                for row in 0..<max(0, rows) {
                    memcpy(
                        UnsafeMutableRawPointer(mutating: destination.row(originY + row, from: originX * destination.bytesPerSample)),
                        source.row(sourceY + row, from: sourceX * source.bytesPerSample), max(0, samples) * source.bytesPerSample
                    )
                }
            }
        }
        return picture
    }

    /// Fills the samples of `plane` that `rect`, in pixels, touches with the bytes of `sample`.
    private func fill(_ rect: CGRect, in plane: PixelPlane, with sample: UInt32) {
        let left = max(0, Int(rect.minX) / plane.across), right = min(plane.width, (Int(rect.maxX) + plane.across - 1) / plane.across)
        let top = max(0, Int(rect.minY) / plane.down), bottom = min(plane.height, (Int(rect.maxY) + plane.down - 1) / plane.down)
        guard left < right, top < bottom else { return }
        var bytes = sample.littleEndian
        for row in top..<bottom {
            let start = UnsafeMutableRawPointer(mutating: plane.row(row, from: left * plane.bytesPerSample))
            memset_pattern4(start, &bytes, (right - left) * plane.bytesPerSample)
        }
    }

    /// The sample of `plane` that the edge of `region`, in pixels, holds most, its bytes in a
    /// 32-bit pattern repeated to fill a sample of fewer bytes.
    private static func background(of region: CGRect, in plane: PixelPlane) -> UInt32 {
        let left = max(0, Int(region.minX) / plane.across), right = min(plane.width, Int(region.maxX) / plane.across) - 1
        let top = max(0, Int(region.minY) / plane.down), bottom = min(plane.height, Int(region.maxY) / plane.down) - 1
        guard left <= right, top <= bottom else { return 0 }
        func sample(_ x: Int, _ y: Int) -> UInt32 {
            let bytes = plane.row(y, from: x * plane.bytesPerSample)
            var value: UInt32 = 0
            for byte in 0..<4 { value |= UInt32(bytes.load(fromByteOffset: byte % plane.bytesPerSample, as: UInt8.self)) << (8 * byte) }
            return value
        }
        var samples: [UInt32] = []
        // Each sample of the edge once: the top and bottom rows, then the sides between them.
        for x in left...right {
            samples.append(sample(x, top))
            if bottom > top { samples.append(sample(x, bottom)) }
        }
        for y in top...bottom where y != top && y != bottom {
            samples.append(sample(left, y))
            if right > left { samples.append(sample(right, y)) }
        }
        return mostCommon(samples)
    }

    private static func mostCommon(_ samples: [UInt32]) -> UInt32 {
        var counts: [UInt32: Int] = [:]
        for sample in samples { counts[sample, default: 0] += 1 }
        return counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? 0
    }

    /// The placements `box`, a unit rectangle of the atlas with a top-left origin, lies in: more
    /// than one for a line Vision read across a gutter, none for one in the gutters alone.
    func placements(of box: CGRect) -> [Placement] {
        let pixels = pixelRect(box)
        return placements.filter { pixels.intersects(CGRect(origin: $0.origin, size: $0.region.size)) }
    }

    /// Where `box`, a unit rectangle of the atlas read in `placement`, stands in a frame of
    /// `frameWidth` by `frameHeight` pixels, as a unit rectangle with a top-left origin: within
    /// the placement's region and the frame, since around the region is only the gutter.
    func frameBox(of box: CGRect, in placement: Placement, frameWidth: Int, frameHeight: Int) -> CGRect {
        let width = Double(frameWidth), height = Double(frameHeight)
        let moved = pixelRect(box)
            .offsetBy(dx: placement.region.minX - placement.origin.x, dy: placement.region.minY - placement.origin.y)
            .intersection(placement.region)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !moved.isNull else { return CGRect(x: placement.region.minX / width, y: placement.region.minY / height, width: 0, height: 0) }
        return CGRect(x: moved.minX / width, y: moved.minY / height, width: moved.width / width, height: moved.height / height)
    }

    private func pixelRect(_ box: CGRect) -> CGRect {
        CGRect(x: box.minX * Double(pixelWidth), y: box.minY * Double(pixelHeight), width: box.width * Double(pixelWidth), height: box.height * Double(pixelHeight))
    }
}

nonisolated extension CGRect {
    /// The rectangle grown outwards to even pixels.
    var evenPixels: CGRect {
        let left = (Int(minX.rounded(.down)) / 2) * 2, top = (Int(minY.rounded(.down)) / 2) * 2
        let right = ((Int(maxX.rounded(.up)) + 1) / 2) * 2, bottom = ((Int(maxY.rounded(.up)) + 1) / 2) * 2
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}
