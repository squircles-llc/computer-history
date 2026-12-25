import Foundation

/// Where the models' files are published, and what each file is. This is the one place that
/// names the source.
///
/// The files are the assets of one release of the app's repository on GitHub, made for the
/// models alone: each is an Apple Archive (LZFSE) of one model's folder, with the entries'
/// types, paths and data and nothing else. Its SHA-256 is checked before it is unpacked, so the
/// installed files are exactly those published. New files are a new release, whose address and
/// files are written here.
nonisolated enum ModelRelease {
    static let address = URL(string: "https://github.com/squircles-llc/computer-history/releases/download/models-2026-12-25b/")!

    /// EmbeddingGemma 2's text encoder and its tokenizer (`EmbeddingModel`).
    static let text = archive(
        "embeddinggemma-2-text.aar", byteCount: 255_391_891, unpackedByteCount: 309_478_435,
        sha256: "dfd661df6cfd3e37429ea9f82154578b9618e3165a8813ab2aea9b26050afcef"
    )
    /// SigLIP 2's encoders and tokenizer, and the picture finder (`PictureModel`).
    static let pictures = archive(
        "siglip2-base-patch16-256.aar", byteCount: 802_595_526, unpackedByteCount: 863_485_763,
        sha256: "44bf16ab5f3e5fa53b3ae787a3dfbe430456541f03012d1a279fa3edf7dad80e"
    )
    /// Cohere Transcribe 2 Nano with its word time heads, and the echo canceller (`TranscriptionModel`).
    static let transcription = archive(
        "cohere-transcribe-2-nano.aar", byteCount: 480_239_210, unpackedByteCount: 551_472_053,
        sha256: "4488df19c258771adeea6a6209b759b383b41220e01a540f2314a7dcde088bd0"
    )
    /// Qwen3-Reranker 0.6B and its tokenizer (`RerankerModel`).
    static let ranking = archive(
        "qwen3-reranker-0.6b.aar", byteCount: 938_712_856, unpackedByteCount: 1_231_494_121,
        sha256: "29faa1399ae1a95e1ac44a72329621ffafff166a076bbef515595099b9e6f89d"
    )

    private static func archive(_ name: String, byteCount: Int64, unpackedByteCount: Int64, sha256: String) -> ModelPackage.Archive {
        ModelPackage.Archive(url: address.appending(path: name), byteCount: byteCount, sha256: sha256, unpackedByteCount: unpackedByteCount)
    }
}
