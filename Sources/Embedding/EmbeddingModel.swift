import Foundation

/// The model that turns text into vectors.
///
/// The model is not part of the app: it is compiled for this Mac and kept beside the library.
nonisolated struct EmbeddingModel: Sendable {
    /// Names the model and its folder. Its vectors are kept under their provenance, which
    /// begins with the identifier.
    let identifier: String
    /// The lengths of input, in tokens, that the model's file has a function for. The file
    /// is one Core ML model with several functions that share its weights; each reads
    /// inputs of one length, and a text is run by the shortest that holds it
    /// (`TextEmbedder`).
    let inputLengths: [Int]
    /// Where the model's files come from, when a source publishes them.
    let download: ModelPackage.Download?

    /// What the model expects in front of a search query.
    static let queryPrefix = "task: search result | query: "

    /// What the model expects in front of a text to be found, as the model's card gives
    /// its prompt for a document: `title: {title} | text: {content}`, with `none` where the
    /// text has no title. The model was trained with a document's title there.
    static func passagePrefix(title: String?) -> String {
        "title: \(title.flatMap { $0.isEmpty ? nil : $0 } ?? "none") | text: "
    }

    /// The most tokens of a title that are given to the model; a longer title is cut. A
    /// title is a line of text, and every window of a long text carries it again: 64 tokens
    /// are an eighth of the 512 that the model reads at once, so seven eighths of every
    /// window stay for the text.
    static let titleTokenLimit = 64

    /// The length of the vectors the model returns.
    static let dimension = 768

    private static let compiledModelName = "Model.mlmodelc"
    private static let tokenizerName = "tokenizer.json"

    /// EmbeddingGemma 2's text encoder. No source publishes its files in the form the app
    /// takes, so it is used when its compiled model and tokenizer are in its folder.
    static let standard = EmbeddingModel(identifier: "embeddinggemma-2-text", inputLengths: [64, 128, 256, 512], download: nil)

    /// The name, in the model's file, of the function that reads inputs of `length` tokens.
    static func functionName(forLength length: Int) -> String {
        "length\(length)"
    }

    /// The model as files on disk.
    var package: ModelPackage {
        ModelPackage(identifier: identifier, productNames: [Self.compiledModelName, Self.tokenizerName], download: download)
    }

    /// What makes the vectors of entries with the files installed in `directory`: the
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
