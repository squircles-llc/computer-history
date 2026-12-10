import Foundation

/// The model that turns text into vectors.
///
/// The model is not part of the app: it is compiled for this Mac and kept beside the library.
nonisolated struct EmbeddingModel: Sendable {
    /// Names the model and its folder. Its vectors are kept under their provenance, which
    /// begins with the identifier.
    let identifier: String
    /// The function to run, for a Core ML package that holds several.
    let functionName: String?
    /// Where the model's files come from, when a source publishes them.
    let download: ModelPackage.Download?

    /// What the model expects in front of a search query and in front of a passage.
    static let queryPrefix = "task: search result | query: "
    static let passagePrefix = "title: none | text: "

    /// The length of the vectors the model returns.
    static let dimension = 768

    private static let compiledModelName = "Model.mlmodelc"
    private static let tokenizerName = "tokenizer.json"

    /// EmbeddingGemma 2's text encoder. No source publishes its files in the form the app
    /// takes, so it is used when its compiled model and tokenizer are in its folder.
    static let standard = EmbeddingModel(identifier: "embeddinggemma-2-text", functionName: nil, download: nil)

    /// The model as files on disk.
    var package: ModelPackage {
        ModelPackage(identifier: identifier, productNames: [Self.compiledModelName, Self.tokenizerName], download: download)
    }

    /// What makes the vectors of passages with the files installed in `directory`: the
    /// compiled model and the tokenizer, run by the code of `TextEmbedder.processingVersion`.
    func provenance(in directory: URL) async throws -> Provenance {
        try await Provenance.make(
            identifier: identifier, products: [Self.compiledModelName, Self.tokenizerName], in: directory,
            processingVersion: TextEmbedder.processingVersion
        )
    }

    static func compiledModelURL(in directory: URL) -> URL {
        directory.appending(path: compiledModelName, directoryHint: .isDirectory)
    }

    static func tokenizerURL(in directory: URL) -> URL {
        directory.appending(path: tokenizerName)
    }
}
