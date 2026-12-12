import CoreGraphics

/// The parts a frame is read in for its text, and how what was read in them becomes the lines
/// of the frame.
///
/// Vision's text recognition, asked to read at full resolution, reads a large picture badly:
/// measured on macOS 27.3, a 5K frame read whole lost or garbled much of its text in every
/// script, and a lone line of text on a region of 2,560 to 3,840 pixels that holds little
/// else was often not found at all. Regions of up to about 2,000 pixels a side read every
/// such line. So a larger frame is read in slices, as in Slicing Aided Hyper Inference
/// (Akyon, Altinuc and Temizel, 2022): the fewest tiles of one size, at most `sideLimit`
/// pixels a side, that overlap by `overlap` pixels. Each tile gives only the text of the
/// zone it owns, which ends halfway through each overlap, as in the overlap-tile strategy
/// of U-Net (Ronneberger, Fischer and Brox, 2015): what is read near a tile's edge is kept
/// from the tile that saw it with picture on both sides. A line that crosses from one zone
/// into the next and was read whole by neither tile is joined from the characters each tile
/// gives in its own zone.
nonisolated struct RecognitionTiles: Equatable {
    /// The longest side, in pixels, of a picture that is read in one piece.
    static let sideLimit = 2048
    /// How much two neighbouring tiles overlap, in pixels. A line up to this wide that lies on
    /// the boundary between two zones is whole in both tiles.
    static let overlap = 400

    struct Tile: Equatable {
        /// The part of the frame the tile shows, as a unit rectangle with a top-left origin.
        let rect: CGRect
        /// The part whose text is taken from this tile.
        let zone: CGRect
    }

    /// The tiles, row by row from the top, each row from the left. One, the whole region, for
    /// a region within the limit.
    let tiles: [Tile]
    let pixelWidth: Int
    let pixelHeight: Int
    /// The part of the frame the tiles cover, as a unit rectangle with a top-left origin: the
    /// whole frame, or a region of it read alone. Its edges are where nothing more was read,
    /// as the frame's edges are.
    let bounds: CGRect

    /// The tiles of a whole frame.
    init(pixelWidth: Int, pixelHeight: Int) {
        self.init(pixelWidth: pixelWidth, pixelHeight: pixelHeight, region: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
    }

    /// The tiles of a region of a frame, in pixels with a top-left origin, on whole pixels:
    /// a region read alone is tiled as a frame of its size would be, where it lies.
    init(pixelWidth: Int, pixelHeight: Int, region: CGRect) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        let width = Double(pixelWidth), height = Double(pixelHeight)
        bounds = CGRect(x: region.minX / width, y: region.minY / height, width: region.width / width, height: region.height / height)
        let columns = Self.spans(of: Int(region.width), from: region.minX), rows = Self.spans(of: Int(region.height), from: region.minY)
        tiles = rows.flatMap { row in
            columns.map { column in
                Tile(
                    rect: CGRect(x: column.tile.lowerBound / width, y: row.tile.lowerBound / height, width: (column.tile.upperBound - column.tile.lowerBound) / width, height: (row.tile.upperBound - row.tile.lowerBound) / height),
                    zone: CGRect(x: column.zone.lowerBound / width, y: row.zone.lowerBound / height, width: (column.zone.upperBound - column.zone.lowerBound) / width, height: (row.zone.upperBound - row.zone.lowerBound) / height)
                )
            }
        }
    }

    /// The stretches of a side of `length` pixels starting at pixel `origin` that the tiles
    /// cover and own, in pixels: the fewest tiles of at most the limit's length that overlap by
    /// the overlap, all of one length, spread evenly.
    private static func spans(of length: Int, from origin: Double) -> [(tile: ClosedRange<Double>, zone: ClosedRange<Double>)] {
        let side = Double(length)
        guard length > sideLimit else { return [(origin...(origin + side), origin...(origin + side))] }
        // n tiles of length t overlapping by v cover n·t − (n − 1)·v.
        var count = 2
        while (length + (count - 1) * overlap + count - 1) / count > sideLimit { count += 1 }
        let tileLength = Double(length + (count - 1) * overlap) / Double(count)
        let step = tileLength - Double(overlap)
        // Each tile starts on a whole pixel and is a whole number of pixels long, both rounded
        // down (the last can end a pixel short of the edge), so that Vision reads the same
        // pixels whatever way it rounds a region of interest.
        let spans = (0..<count).map { index in
            let start = (Double(index) * step).rounded(.down)
            return (start: start, end: start + tileLength.rounded(.down))
        }
        // A zone ends in the middle of the overlap with the next tile, where the next one's
        // zone starts: one boundary for both, so that no pixel is in neither.
        let boundaries = [0] + (1..<count).map { (spans[$0 - 1].end + spans[$0].start) / 2 } + [side]
        return spans.indices.map { index in
            ((origin + spans[index].start)...(origin + spans[index].end), (origin + boundaries[index])...(origin + boundaries[index + 1]))
        }
    }

    /// A character of a line, kept or let go as one where the line crosses from one zone
    /// into the next. The zones end 200 pixels from the edges of the tiles, so a character
    /// is kept from a tile that saw it with picture on both sides, also inside a word that
    /// is longer than the overlap.
    struct Piece: Equatable, Sendable {
        let text: String
        /// Where it stands in the frame, as a unit rectangle with a top-left origin.
        let box: CGRect
        /// Whether a space stood before it in the line.
        let followsSpace: Bool
    }

    /// A line as one tile read it.
    struct Reading: Sendable {
        let text: String
        /// Where it stands in the frame, as a unit rectangle with a top-left origin.
        let box: CGRect
        /// The line in pieces, from its start to its end. Asked for only when the line
        /// crosses the edge of the tile's zone.
        let pieces: @Sendable () -> [Piece]
    }

    /// The part of a line that lies in the zone of the tile that read it.
    private struct Part {
        var text: String
        var box: CGRect
        /// Whether pieces were left to the tile on that side, and whether the cut fell at a space.
        var cutBefore: Cut?
        var cutAfter: Cut?
    }

    private struct Cut {
        let isAtSpace: Bool
    }

    /// The lines of the frame, from what each tile read, in the order of `tiles`: from the top
    /// down, and from the left among lines that start at the same height.
    ///
    /// A line that a tile read whole, away from the tile's edges inside the frame, is taken as
    /// that tile read it, once: where tiles overlap, the same line read whole by two of them
    /// is kept from the tile whose zone holds its middle. As in tiled object detection,
    /// what a tile's edge cuts is not taken from that tile while another tile saw it whole.
    /// A line that no tile read whole, longer than a tile or than the overlap, is joined from
    /// the parts of it in each zone.
    func lines(from readings: [[Reading]]) -> [FrameContent.Line] {
        guard tiles.count > 1 else { return (readings.first ?? []).map { FrameContent.Line(text: $0.text, box: $0.box) } }
        var whole: [(reading: Reading, isInZone: Bool)] = []
        var cut: [[Reading]] = []
        for (tile, read) in zip(tiles, readings) {
            var cutHere: [Reading] = []
            for reading in read {
                if isAwayFromInnerEdges(reading.box, of: tile.rect) {
                    whole.append((reading, tile.zone.contains(CGPoint(x: reading.box.midX, y: reading.box.midY))))
                } else {
                    cutHere.append(reading)
                }
            }
            cut.append(cutHere)
        }
        var kept: [Reading] = []
        for candidate in whole.filter(\.isInZone) + whole.filter({ !$0.isInZone }) where !kept.contains(where: { Self.isSameLine($0.box, candidate.reading.box) }) {
            kept.append(candidate.reading)
        }
        var parts: [Part] = []
        for (tile, read) in zip(tiles, cut) {
            let uncovered = read.filter { reading in !kept.contains { Self.covers($0.box, reading.box) } }
            var own = uncovered.compactMap { part(of: $0, in: tile.zone) }
            // A part cut off at its start goes on from one of the tile to the left, cut off at its end.
            for index in own.indices where own[index].cutBefore != nil {
                let candidates = parts.indices.filter { parts[$0].cutAfter != nil && Self.areOnOneLine(parts[$0].box, own[index].box) }
                guard let previous = candidates.max(by: { Self.sharedHeight(parts[$0].box, own[index].box) < Self.sharedHeight(parts[$1].box, own[index].box) }),
                      let before = parts[previous].cutAfter, let after = own[index].cutBefore else { continue }
                own[index].text = parts[previous].text + (before.isAtSpace && after.isAtSpace ? " " : "") + own[index].text
                own[index].box = parts[previous].box.union(own[index].box)
                own[index].cutBefore = parts[previous].cutBefore
                parts.remove(at: previous)
            }
            parts += own
        }
        let lines = kept.map { FrameContent.Line(text: $0.text, box: $0.box) } + parts.map { FrameContent.Line(text: $0.text, box: $0.box) }
        return lines.sorted { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }
    }

    /// How near a tile's edge, in pixels, a line counts as cut by it. Vision leaves out the
    /// characters an edge cuts, so the box of a cut line can stop short of the edge by about
    /// the width of a character of large text.
    static let edgeMargin = 64.0

    /// Whether a box keeps clear of the edges of the tile that lie inside the tiles' bounds.
    private func isAwayFromInnerEdges(_ box: CGRect, of tile: CGRect) -> Bool {
        let marginX = Self.edgeMargin / Double(pixelWidth), marginY = Self.edgeMargin / Double(pixelHeight)
        return (tile.minX <= bounds.minX || box.minX > tile.minX + marginX) && (tile.maxX >= bounds.maxX || box.maxX < tile.maxX - marginX)
            && (tile.minY <= bounds.minY || box.minY > tile.minY + marginY) && (tile.maxY >= bounds.maxY || box.maxY < tile.maxY - marginY)
    }

    /// Whether two boxes are the same line read twice: their intersection is more than half
    /// their union, the criterion of the PASCAL VOC benchmark for matching boxes.
    private static func isSameLine(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = area(a.intersection(b))
        return shared > (area(a) + area(b) - shared) / 2
    }

    /// Whether a line read whole covers most of a part of a line that a tile's edge cut.
    private static func covers(_ line: CGRect, _ part: CGRect) -> Bool {
        area(line.intersection(part)) > area(part) / 2
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }

    /// What of a line belongs to a zone: all of it when it lies in the zone, none when its
    /// middle is above or below the zone or all of it is to one side, else the pieces whose
    /// middles are in the zone.
    private func part(of reading: Reading, in zone: CGRect) -> Part? {
        // A line belongs to the row of tiles that owns its middle, at the bottom edge to the row above.
        guard reading.box.midY >= zone.minY, reading.box.midY < zone.maxY || zone.maxY >= bounds.maxY else { return nil }
        if reading.box.minX >= zone.minX, reading.box.maxX <= zone.maxX { return Part(text: reading.text, box: reading.box) }
        guard reading.box.maxX > zone.minX, reading.box.minX < zone.maxX else { return nil }
        let pieces = reading.pieces()
        // A piece on a boundary belongs to the zone its middle is in, so the two tiles that
        // read it agree on which of them keeps it.
        let kept = pieces.indices.filter { pieces[$0].box.midX >= zone.minX && (pieces[$0].box.midX < zone.maxX || zone.maxX >= bounds.maxX) }
        guard let first = kept.first, let last = kept.last else { return nil }
        var text = ""
        for index in first...last {
            if index > first, pieces[index].followsSpace { text += " " }
            text += pieces[index].text
        }
        let box = pieces[first...last].reduce(pieces[first].box) { $0.union($1.box) }
        return Part(
            text: text, box: box,
            cutBefore: first > 0 ? Cut(isAtSpace: pieces[first].followsSpace) : nil,
            cutAfter: last < pieces.count - 1 ? Cut(isAtSpace: pieces[last + 1].followsSpace) : nil
        )
    }

    /// How much of their heights two boxes share.
    private static func sharedHeight(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(0, min(a.maxY, b.maxY) - max(a.minY, b.minY))
    }

    /// Whether two boxes stand on one line: they share more than half the height of the lower one.
    private static func areOnOneLine(_ a: CGRect, _ b: CGRect) -> Bool {
        sharedHeight(a, b) > min(a.height, b.height) / 2
    }
}
