import Foundation

/// The models that find the pictures on a screen and turn pictures and words into vectors
/// that can be compared, and where their files live.
///
/// The models are not part of the app. They are used when their compiled files are in the
/// library's folder; without them no picture is indexed and none is found.
nonisolated struct PictureModel: Sendable {
    /// Names the vector space and the way pictures are found. Vectors made under another
    /// identifier are discarded.
    let identifier: String
    /// The length of the vectors.
    let dimension: Int
    /// The side of the square picture the image encoder takes.
    let side: Int
    /// How many tokens the text encoder takes.
    let sequenceLength: Int
    /// The model's own scale and offset that turn the similarity of a picture and a text
    /// into the probability that they belong together: sigmoid(scale * cosine + bias).
    let logitScale: Float
    let logitBias: Float

    /// SigLIP 2 (base, patch 16, 256 pixels) with FastSAM-s and YOLO26-s DocLayNet as the
    /// finders of pictures.
    static let standard = PictureModel(
        identifier: "siglip2-base-patch16-256", dimension: 768, side: 256, sequenceLength: 64,
        logitScale: 112.90117645263672, logitBias: -16.77180290222168
    )

    /// The probability, as the model was trained to give it, that a picture and a text
    /// whose vectors have this cosine belong together.
    func probability(cosine: Float) -> Float {
        1 / (1 + exp(-(logitScale * cosine + logitBias)))
    }

    // MARK: On disk

    func directory(in location: LibraryLocation) -> URL {
        location.directory.appending(path: "Models/\(identifier)", directoryHint: .isDirectory)
    }

    static func imageEncoderURL(in directory: URL) -> URL { directory.appending(path: "ImageEncoder.mlmodelc", directoryHint: .isDirectory) }
    static func textEncoderURL(in directory: URL) -> URL { directory.appending(path: "TextEncoder.mlmodelc", directoryHint: .isDirectory) }
    static func segmentFinderURL(in directory: URL) -> URL { directory.appending(path: "SegmentFinder.mlmodelc", directoryHint: .isDirectory) }
    static func layoutFinderURL(in directory: URL) -> URL { directory.appending(path: "LayoutFinder.mlmodelc", directoryHint: .isDirectory) }
    static func tokenizerURL(in directory: URL) -> URL { directory.appending(path: "tokenizer.json") }

    func isInstalled(in location: LibraryLocation) -> Bool {
        let directory = directory(in: location)
        return [
            Self.imageEncoderURL(in: directory), Self.textEncoderURL(in: directory), Self.segmentFinderURL(in: directory),
            Self.layoutFinderURL(in: directory), Self.tokenizerURL(in: directory),
        ].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }
}
