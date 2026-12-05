import Foundation

/// The model that turns text into vectors, and where its files are downloaded from.
///
/// The model is not part of the app: it is downloaded when the user asks for it, compiled
/// for this Mac and kept beside the library.
nonisolated struct EmbeddingModel: Sendable {
    /// One file to download. `sha256` is checked when it is known.
    struct File: Sendable {
        let path: String
        let url: URL
        let byteCount: Int64
        let sha256: String?
    }

    /// Names the vector space. Vectors made under another identifier are discarded.
    let identifier: String
    let files: [File]
    /// The Core ML package among `files`, as a path relative to the download.
    let packagePath: String
    /// The tokenizer definition among `files`.
    let tokenizerPath: String
    /// The function to run, for a package that holds several.
    let functionName: String?

    var byteCount: Int64 { files.reduce(0) { $0 + $1.byteCount } }

    /// What the model expects in front of a search query and in front of a passage.
    static let queryPrefix = "task: search result | query: "
    static let passagePrefix = "title: none | text: "

    /// The length of the vectors the model returns.
    static let dimension = 768

    /// EmbeddingGemma 2's text encoder as a Core ML package with 4-bit weights, from a
    /// public conversion pinned to one revision.
    static let standard: EmbeddingModel = {
        let base = "https://huggingface.co/Mannyking/embeddinggemma-2-text-270m-coreml/resolve/20e679470b34cb531c160f03b64570c6e0d1f17d/"
        let package = "int4-ios18/EmbeddingGemma2Int4.mlpackage"
        func file(_ path: String, _ byteCount: Int64, _ sha256: String?) -> File {
            File(path: path, url: URL(string: base + path)!, byteCount: byteCount, sha256: sha256)
        }
        return EmbeddingModel(
            identifier: "embeddinggemma-2-text",
            files: [
                file("\(package)/Manifest.json", 617, nil),
                file(
                    "\(package)/Data/com.apple.CoreML/model.mlmodel", 939_027,
                    "2f883d245ab9cd5ac5d915fb6a6980d31aa90983ddc70283dba9640682324463"
                ),
                file(
                    "\(package)/Data/com.apple.CoreML/weights/weight.bin", 174_966_400,
                    "820e82057f599044292563592235f00846a141e647dc45e496fb1b54f6345fb9"
                ),
                file("tokenizer/tokenizer.json", 32_170_510, "4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4"),
            ],
            packagePath: package, tokenizerPath: "tokenizer/tokenizer.json", functionName: nil
        )
    }()

    // MARK: On disk

    /// The folder an installed model lives in, under the library's folder.
    func directory(in location: LibraryLocation) -> URL {
        location.directory.appending(path: "Models/\(identifier)", directoryHint: .isDirectory)
    }

    static func compiledModelURL(in directory: URL) -> URL {
        directory.appending(path: "Model.mlmodelc", directoryHint: .isDirectory)
    }

    static func tokenizerURL(in directory: URL) -> URL {
        directory.appending(path: "tokenizer.json")
    }

    func isInstalled(in location: LibraryLocation) -> Bool {
        let directory = directory(in: location)
        return FileManager.default.fileExists(atPath: Self.compiledModelURL(in: directory).path)
            && FileManager.default.fileExists(atPath: Self.tokenizerURL(in: directory).path)
    }
}
