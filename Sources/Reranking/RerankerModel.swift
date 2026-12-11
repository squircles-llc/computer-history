import Foundation

/// The model that judges whether a piece of text answers a search: Qwen3-Reranker-0.6B.
///
/// It reads the query and the text in one prompt and answers "yes" or "no"; its score is the
/// probability of "yes", as its publisher scores it. The model is not part of the app: it is
/// compiled for this Mac and kept beside the library.
nonisolated struct RerankerModel: Sendable {
    /// Names the model and its folder.
    let identifier: String
    /// The lengths of input, in tokens, that the model's file has a function for. The file
    /// is one Core ML model with several functions that share its weights; each reads
    /// inputs of one length, and a pair is run by the shortest that holds it (`Reranker`).
    let inputLengths: [Int]

    private static let compiledModelName = "Model.mlmodelc"
    private static let tokenizerName = "tokenizer.json"

    /// Qwen3-Reranker-0.6B. No source publishes its files in the form the app takes, so it is
    /// used when its compiled model and tokenizer are in its folder.
    static let standard = RerankerModel(identifier: "qwen3-reranker-0.6b", inputLengths: [256, 384, 512])

    /// The prompt of the publisher's example, in which the instruction, the query and the
    /// document stand between `promptPrefix` and `promptSuffix`.
    static let promptPrefix = """
        <|im_start|>system
        Judge whether the Document meets the requirements based on the Query and the Instruct provided. \
        Note that the answer can only be "yes" or "no".<|im_end|>
        <|im_start|>user

        """
    static let promptSuffix = """
        <|im_end|>
        <|im_start|>assistant
        <think>

        </think>


        """
    /// The instruction the publisher gives for search when no task of its own is written.
    static let instruction = "Given a web search query, retrieve relevant passages that answer the query"

    /// What stands between the prefix and the suffix for one pair.
    static func body(query: String, document: String) -> String {
        "<Instruct>: \(instruction)\n<Query>: \(query)\n<Document>: \(document)"
    }

    /// The special token a shorter input is filled out with after its end.
    static let paddingToken = "<|endoftext|>"

    /// The name, in the model's file, of the function that reads inputs of `length` tokens.
    static func functionName(forLength length: Int) -> String {
        "length\(length)"
    }

    /// The model as files on disk.
    var package: ModelPackage {
        ModelPackage(identifier: identifier, productNames: [Self.compiledModelName, Self.tokenizerName], download: nil)
    }

    static func compiledModelURL(in directory: URL) -> URL {
        directory.appending(path: compiledModelName, directoryHint: .isDirectory)
    }

    static func tokenizerURL(in directory: URL) -> URL {
        directory.appending(path: tokenizerName)
    }
}
