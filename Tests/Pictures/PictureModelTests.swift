import CoreGraphics
import Foundation
import Testing
@testable import App

/// Runs the real picture models when `TEST_RUNNER_PICTURE_MODEL_DIRECTORY` names the folder
/// of installed ones (`Models/<identifier>` in the library's folder); the models are too
/// large to keep with the tests.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PICTURE_MODEL_DIRECTORY"] != nil), .temporaryFolder)
struct PictureModelTests {
    private let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PICTURE_MODEL_DIRECTORY"] ?? "")

    private func screen(_ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> PixelImage {
        let width = 1280, height = 720
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let (red, green, blue) = color(column, row)
                bytes[(row * width + column) * 4] = red
                bytes[(row * width + column) * 4 + 1] = green
                bytes[(row * width + column) * 4 + 2] = blue
            }
        }
        return PixelImage(width: width, height: height, bytes: bytes)
    }

    /// Token identifiers from the model's published tokenizer, for lower-cased text with the end token.
    @Test func queriesBecomeTheModelsTokens() throws {
        let tokenizer = try TextTokenizer(contentsOf: PictureModel.tokenizerURL(in: directory))
        let expected: [(String, [Int32])] = [
            ("pear", [8747, 1]),
            ("Pear", [8747, 1]),
            ("a photo of a pear", [235250, 2686, 576, 476, 21338, 1]),
            ("päärynä", [235263, 12122, 38681, 235383, 1]),
            ("pear.", [8747, 235265, 1]),
            (" pear", [21338, 1]),
            ("🍐", [247929, 1]),
            ("2026", [235284, 235276, 235284, 235318, 1]),
        ]
        for (text, tokens) in expected {
            #expect(tokenizer.encode(text.lowercased()) + [TextTokenizer.endToken] == tokens, "\(text)")
        }
    }

    @Test(.timeLimit(.minutes(60))) func aScreenIsFoundByWordsForWhatItShows() async throws {
        let libraryDirectory = TemporaryFolder.current.appending(path: "PictureModelTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: libraryDirectory))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        let model = PictureModel.standard
        let encoder = PictureEncoder(model: model, directory: directory, loader: .coreML)
        try await library.preparePictures(for: try await model.provenance(in: directory), ranges: model.vectorRanges)

        let screens = [screen { _, _ in (220, 20, 20) }, screen { _, _ in (20, 20, 220) }]
        for (offset, screen) in screens.enumerated() {
            let id = Int64(offset + 1)
            try await library.insert(FrameRecord(id: id, date: start.addingTimeInterval(Double(id)), chunkID: 1, chunkIndex: offset, windowSpanID: nil))
            let cuts = try await encoder.cuts(of: screen)
            // The whole screen comes first, and the same screen gives the same cuts again.
            #expect(cuts.first?.box == CGRect(x: 0, y: 0, width: 1, height: 1))
            #expect(try await encoder.cuts(of: screen).map(\.hash) == cuts.map(\.hash))
            let vectors = try await encoder.vectors(for: cuts.map(\.input))
            #expect(vectors.count == cuts.count)
            for vector in vectors {
                #expect(vector.count == model.dimension)
                #expect(abs(vector.reduce(0) { $0 + $1 * $1 } - 1) < 0.001)
            }
            try await library.setPictures(zip(cuts, vectors).map { FramePicture(hash: $0.hash, vector: model.vectorRanges.coded($1), box: $0.box) }, forFrame: id)
        }

        let search = PictureSearch(library: library, encoder: PictureQueryEncoder(model: model, directory: directory))
        let red = try await search.matches(for: "a red screen", limit: 100)
        let blue = try await search.matches(for: "a blue screen", limit: 100)
        #expect(red.first?.appearances.first?.frame.id == 1)
        #expect(blue.first?.appearances.first?.frame.id == 2)
        #expect((red.first?.cosine ?? 0) > (red.last?.cosine ?? 1) || red.count == 1)
        #expect(red.allSatisfy { $0.probability == model.probability(cosine: $0.cosine) })
        #expect(try await search.matches(for: "  ", limit: 100).isEmpty)
    }
}
