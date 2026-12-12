import CoreGraphics
import Testing
@testable import App

/// The parts a frame is read in, and how a line read in two of them is joined again.
struct RecognitionTilesTests {
    @Test func aFrameWithinTheLimitIsOneTile() {
        let tiles = RecognitionTiles(pixelWidth: 1920, pixelHeight: 1080).tiles
        #expect(tiles.map(\.rect) == [CGRect(x: 0, y: 0, width: 1, height: 1)])
    }

    /// A 5K frame is three columns and two rows of tiles of one size, each at most 2,048
    /// pixels a side, on whole pixels, overlapping by about 400 pixels; the zones meet in the
    /// middle of each overlap and cover the frame once. A tile holds its zone, but for the last
    /// pixel of the frame where the tiles' length is rounded down.
    @Test func aLargerFrameIsEvenTilesThatOverlap() {
        let tiles = RecognitionTiles(pixelWidth: 5120, pixelHeight: 2880).tiles
        #expect(tiles.count == 6)
        for tile in tiles {
            #expect(tile.rect.width * 5120 <= 2048 && tile.rect.height * 2880 <= 2048)
            for edge in [tile.rect.minX * 5120, tile.rect.maxX * 5120, tile.rect.minY * 2880, tile.rect.maxY * 2880] {
                #expect(abs(edge - edge.rounded()) < 0.000_1)
            }
            #expect(tile.zone.minX >= tile.rect.minX && tile.zone.minY >= tile.rect.minY)
            #expect((tile.zone.maxX - tile.rect.maxX) * 5120 <= 1.000_1 && (tile.zone.maxY - tile.rect.maxY) * 2880 <= 1.000_1)
        }
        let columns = tiles.prefix(3)
        for (left, right) in zip(columns, columns.dropFirst()) {
            #expect(abs((left.rect.maxX - right.rect.minX) * 5120 - 400) <= 1)
            #expect(abs(left.zone.maxX - right.zone.minX) < 0.000_001)
        }
        let area = tiles.reduce(0) { $0 + $1.zone.width * $1.zone.height }
        #expect(abs(area - 1) < 0.000_001)
    }

    /// Where the tiles' length is rounded, the zones still meet: no pixel is in no zone.
    @Test(arguments: [3840, 4097, 6017]) func zonesMeetWhateverTheLength(width: Int) {
        let tiles = RecognitionTiles(pixelWidth: width, pixelHeight: 1000).tiles
        #expect(tiles.count >= 2)
        for (left, right) in zip(tiles, tiles.dropFirst()) { #expect(abs(left.zone.maxX - right.zone.minX) * Double(width) < 0.001) }
    }

    /// A line that crosses from one zone into the next is read in both tiles; each keeps the
    /// words whose middles are in its zone, and the two parts are one line again.
    @Test func aLineAcrossTwoZonesIsJoined() {
        let tiles = RecognitionTiles(pixelWidth: 3200, pixelHeight: 1000)
        #expect(tiles.tiles.count == 2)
        let boundary = tiles.tiles[0].zone.maxX
        let words = ["Quarterly", "report", "due", "Friday"]
        // Four words of equal width, the boundary between the second and the third.
        let width = 0.05, start = boundary - 2 * width
        let pieces = words.indices.map { index in
            RecognitionTiles.Piece(
                text: words[index], box: CGRect(x: start + Double(index) * width, y: 0.5, width: width * 0.9, height: 0.02),
                followsSpace: index > 0
            )
        }
        let box = pieces.dropFirst().reduce(pieces[0].box) { $0.union($1.box) }
        let reading = RecognitionTiles.Reading(text: words.joined(separator: " "), box: box) { pieces }
        let lines = tiles.lines(from: [[reading], [reading]])
        #expect(lines.map(\.text) == ["Quarterly report due Friday"])
        #expect(lines.first?.box == box)
    }

    /// A line that two tiles both read whole, in their overlap, is one line, as the tile
    /// whose zone holds its middle read it; what a tile's edge cut of a line another tile
    /// read whole is not taken.
    @Test func aLineReadWholeByTwoTilesIsKeptOnce() {
        let tiles = RecognitionTiles(pixelWidth: 3200, pixelHeight: 1000)
        let inOverlap = CGRect(x: 0.47, y: 0.3, width: 0.05, height: 0.02)
        func reading(_ text: String, _ box: CGRect) -> RecognitionTiles.Reading {
            RecognitionTiles.Reading(text: text, box: box) { [RecognitionTiles.Piece(text: text, box: box, followsSpace: false)] }
        }
        // The right tile's edge cuts a long line that the left tile read whole.
        let long = CGRect(x: 0.2, y: 0.6, width: 0.3, height: 0.02)
        let cutByEdge = CGRect(x: tiles.tiles[1].rect.minX, y: 0.6, width: 0.5 - tiles.tiles[1].rect.minX, height: 0.02)
        let lines = tiles.lines(from: [
            [reading("Overlap", inOverlap), reading("The whole long line", long)],
            [reading("Overlap", inOverlap), reading("long line", cutByEdge)],
        ])
        #expect(lines.map(\.text) == ["Overlap", "The whole long line"])
    }
}
