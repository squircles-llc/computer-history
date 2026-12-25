import AVFoundation
import CryptoKit
import Foundation
import Synchronization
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

    /// What the code says of the released files holds for the installed ones, which are those. New files or a new version make this fail:
    /// name what they were compared with, or take the names out.
    @Test func theFilesNamedAsTheSameAreTheInstalledOnes() async throws {
        let provenance = try await PictureModel.standard.provenance(in: directory)
        #expect(PictureEncoder.sameVectors.keys.sorted() == [provenance.vectors.description])
        #expect(PictureEncoder.sameRegions.keys.sorted() == [provenance.regions.description])
        let together = try await Provenance.make(
            identifier: "siglip2-base-patch16-256", products: ["ImageEncoder.mlmodelc", "LayoutFeatures.mlmodelc", "LayoutDecoder.safetensors"],
            in: directory, processingVersion: 6
        )
        #expect(provenance.sameVectors == [together.description] && provenance.sameRegions == [together.description])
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
            let regions = try await encoder.regions(of: LayoutFinder.Input(screen))
            let cuts = encoder.cuts(of: screen, in: regions)
            // The whole screen comes first, and the same screen gives the same cuts again.
            #expect(cuts.first?.box == CGRect(x: 0, y: 0, width: 1, height: 1))
            #expect(try await encoder.regions(of: LayoutFinder.Input(screen)) == regions)
            #expect(encoder.cuts(of: screen, in: regions).map(\.hash) == cuts.map(\.hash))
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

    /// Looks at the frames of recordings as the app does and prints how long each recording takes; of each, writes the pictures of every frame, with the
    /// vectors the image encoder gave, to compare one version with another.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PICTURE_RECORDINGS"] != nil), .timeLimit(.minutes(60))) func thePicturesOfRecordings() async throws {
        struct Shown: Encodable {
            /// The frame's place in the recording, its pictures' places on the screen, and their hashes.
            let frame: Int, boxes: [[Double]], hashes: [String]
        }
        struct Pictures: Encodable {
            let seconds: Double, frames: [Shown], vectors: [String: [Float]]
        }
        @Sendable func name(_ hash: Data) -> String { hash.map { String(format: "%02x", $0) }.joined() }
        let environment = ProcessInfo.processInfo.environment
        let output = try #require(environment["PICTURE_RECORDINGS_OUTPUT"].map { URL(fileURLWithPath: $0) })
        let model = PictureModel.standard
        for path in environment["PICTURE_RECORDINGS", default: ""].split(separator: ":") {
            let recording = URL(fileURLWithPath: String(path)), title = recording.deletingPathExtension().lastPathComponent
            let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: title)))
            let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
            try FileManager.default.copyItem(at: recording, to: library.location.chunkURL(relativePath: "1.mov"))
            let track = try #require(try await AVURLAsset(url: recording).loadTracks(withMediaType: .video).first)
            let size = try await track.load(.naturalSize), duration = try await track.load(.timeRange).duration
            let frameCount = Int((duration.seconds * Double(ChunkRecord.frameRate)).rounded())
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: Int(size.width), height: Int(size.height), startDate: start))
            for index in 0..<frameCount {
                try await library.insert(FrameRecord(id: Int64(index + 1), date: start.addingTimeInterval(Double(index) * 2), chunkID: 1, chunkIndex: index, windowSpanID: nil))
            }
            try await library.sealChunk(id: 1, frameCount: frameCount, byteCount: 0)
            try await library.preparePictures(for: try await model.provenance(in: directory), ranges: model.vectorRanges)
            let vectors = Mutex([String: [Float]]())
            let real = PictureEncoder.Loader.coreML
            let loader = PictureEncoder.Loader(checkPlacement: real.checkPlacement, renewFiles: real.renewFiles, loadFinder: real.loadFinder) { directory in
                let encode = try real.loadEncoder(directory)
                return { inputs in
                    let made = try encode(inputs)
                    vectors.withLock { for (input, vector) in zip(inputs, made) { $0[name(Data(SHA256.hash(data: input.bytes).prefix(16)))] = vector } }
                    return made
                }
            }
            let pictures = PictureIndexer(library: library, encoder: PictureEncoder(model: model, directory: directory, loader: loader), clock: ContinuousClock())
            let begin = ContinuousClock.now
            // Its frames are done as those of a chunk just sealed, at background priority; nothing here waits on them, which would raise them.
            pictures.chunkWasSealed(startingAt: start)
            while try await library.pictureProgress().lookedAt < frameCount { try await Task.sleep(for: .milliseconds(100)) }
            let seconds = (ContinuousClock.now - begin) / .seconds(1)
            try await library.commit()
            print("\(title): \(frameCount) frames, \(vectors.withLock { $0.count }) pictures encoded, \(seconds) s")
            let rows = try SQLiteDatabase.beside(library).query(
                """
                SELECT frame.chunkIndex, framePicture.box, picture.hash FROM framePicture JOIN frame ON frame.id = framePicture.frameID
                JOIN picture ON picture.id = framePicture.pictureID ORDER BY frame.chunkIndex
                """
            ) { ($0.integer(0), FramePicture.unpacked($0.data(1)), $0.data(2)) }
            let frames = Dictionary(grouping: rows, by: \.0).sorted { $0.key < $1.key }.map { index, rows in
                Shown(frame: Int(index), boxes: rows.map { [$0.1.minX, $0.1.minY, $0.1.width, $0.1.height] }, hashes: rows.map { name($0.2) })
            }
            let result = Pictures(seconds: seconds, frames: frames, vectors: vectors.withLock { $0 })
            try JSONEncoder().encode(result).write(to: output.appending(path: title + ".json"))
        }
    }
}
