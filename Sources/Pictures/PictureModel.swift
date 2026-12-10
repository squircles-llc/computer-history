import Foundation

/// The models that find the pictures on a screen and turn pictures and words into vectors
/// that can be compared, and where their files live.
///
/// The models are not part of the app. They are used when their compiled files are in the
/// library's folder; without them no picture is indexed and none is found. They count as
/// one model: one identifier, one folder, one download.
nonisolated struct PictureModel: Sendable {
    /// Names the models and their folder. What is stored from them is kept under its
    /// provenance, which begins with the identifier.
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
    /// Where the models' files come from, when a source publishes them.
    let download: ModelPackage.Download?

    /// SigLIP 2 (base, patch 16, 256 pixels) with FastSAM-s and YOLO26-s DocLayNet as the
    /// finders of pictures.
    static let standard = PictureModel(
        identifier: "siglip2-base-patch16-256", dimension: 768, side: 256, sequenceLength: 64,
        logitScale: 112.90117645263672, logitBias: -16.77180290222168, download: nil
    )

    /// The probability, as the model was trained to give it, that a picture and a text
    /// whose vectors have this cosine belong together.
    func probability(cosine: Float) -> Float {
        1 / (1 + exp(-(logitScale * cosine + logitBias)))
    }

    // MARK: On disk

    private static let imageEncoderName = "ImageEncoder.mlmodelc"
    private static let textEncoderName = "TextEncoder.mlmodelc"
    private static let segmentFinderName = "SegmentFinder.mlmodelc"
    private static let layoutFinderName = "LayoutFinder.mlmodelc"
    private static let tokenizerName = "tokenizer.json"

    /// The models as files on disk.
    var package: ModelPackage {
        ModelPackage(
            identifier: identifier,
            productNames: [Self.imageEncoderName, Self.textEncoderName, Self.segmentFinderName, Self.layoutFinderName, Self.tokenizerName],
            download: download
        )
    }

    /// What makes the stored pictures with the files installed in `directory`: the finders,
    /// which decide the pictures of a screen, and the image encoder, which makes their
    /// vectors, run by the code of `PictureEncoder.processingVersion`. The text encoder and
    /// the tokenizer make only the vectors of queries.
    func provenance(in directory: URL) async throws -> Provenance {
        try await Provenance.make(
            identifier: identifier, products: [Self.imageEncoderName, Self.segmentFinderName, Self.layoutFinderName], in: directory,
            processingVersion: PictureEncoder.processingVersion
        )
    }

    static func imageEncoderURL(in directory: URL) -> URL { directory.appending(path: imageEncoderName, directoryHint: .isDirectory) }
    static func textEncoderURL(in directory: URL) -> URL { directory.appending(path: textEncoderName, directoryHint: .isDirectory) }
    static func segmentFinderURL(in directory: URL) -> URL { directory.appending(path: segmentFinderName, directoryHint: .isDirectory) }
    static func layoutFinderURL(in directory: URL) -> URL { directory.appending(path: layoutFinderName, directoryHint: .isDirectory) }
    static func tokenizerURL(in directory: URL) -> URL { directory.appending(path: tokenizerName) }
}
