import Foundation

/// The models that find the pictures on a screen and turn pictures and words into vectors
/// that can be compared, and where their files live.
///
/// The models are not part of the app. They are used when their files are in the library's
/// folder; without them no picture is indexed and none is found. They count as
/// one model: one identifier, one folder, one download.
nonisolated struct PictureModel: Sendable {
    /// Names the models and their folder. What is stored from them is kept under its
    /// provenance, which begins with the identifier.
    let identifier: String
    /// The length of the vectors.
    var dimension: Int { vectorRanges.dimension }
    /// The range of each dimension of the image encoder's vectors, by which they are stored
    /// in a byte a component (`VectorRanges`).
    let vectorRanges: VectorRanges
    /// The side of the square picture the image encoder takes.
    let side: Int
    /// How many tokens the text encoder takes.
    let sequenceLength: Int
    /// The model's own scale and offset that turn the similarity of a picture and a text
    /// into the probability that they belong together: sigmoid(scale * cosine + bias).
    let logitScale: Float
    let logitBias: Float

    /// SigLIP 2 (base, patch 16, 256 pixels) with PP-DocLayoutV4 as the finder of pictures.
    static let standard = PictureModel(
        identifier: "siglip2-base-patch16-256", vectorRanges: VectorRanges(resource: "PictureVectorRanges"), side: 256, sequenceLength: 64,
        logitScale: 112.90117645263672, logitBias: -16.77180290222168
    )

    /// The probability, as the model was trained to give it, that a picture and a text
    /// whose vectors have this cosine belong together.
    func probability(cosine: Float) -> Float {
        1 / (1 + exp(-(logitScale * cosine + logitBias)))
    }

    // MARK: On disk

    private static let imageEncoderName = "ImageEncoder.mlmodelc"
    private static let textEncoderName = "TextEncoder.mlmodelc"
    private static let layoutFeaturesName = "LayoutFeatures.mlmodelc"
    private static let layoutBoxesName = "LayoutBoxes.mlmodelc"
    private static let tokenizerName = "tokenizer.json"

    /// The models as files on disk.
    var package: ModelPackage {
        ModelPackage(
            identifier: identifier,
            productNames: [Self.imageEncoderName, Self.textEncoderName, Self.layoutFeaturesName, Self.layoutBoxesName, Self.tokenizerName],
            archives: [ModelRelease.pictures]
        )
    }

    /// What makes the stored pictures with the files installed in `directory`: the finder,
    /// which decides the pictures of a screen, and the image encoder, which makes their
    /// vectors, run by the code of `PictureEncoder.processingVersion`. The text encoder and
    /// the tokenizer make only the vectors of queries.
    func provenance(in directory: URL) async throws -> Provenance {
        try await Provenance.make(
            identifier: identifier, products: [Self.imageEncoderName, Self.layoutFeaturesName, Self.layoutBoxesName], in: directory,
            processingVersion: PictureEncoder.processingVersion
        )
    }

    static func imageEncoderURL(in directory: URL) -> URL { directory.appending(path: imageEncoderName, directoryHint: .isDirectory) }
    static func textEncoderURL(in directory: URL) -> URL { directory.appending(path: textEncoderName, directoryHint: .isDirectory) }
    static func layoutFeaturesURL(in directory: URL) -> URL { directory.appending(path: layoutFeaturesName, directoryHint: .isDirectory) }
    static func layoutBoxesURL(in directory: URL) -> URL { directory.appending(path: layoutBoxesName, directoryHint: .isDirectory) }
    static func tokenizerURL(in directory: URL) -> URL { directory.appending(path: tokenizerName) }
}
