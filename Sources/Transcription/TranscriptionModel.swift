import Foundation

/// The model that writes down speech in recorded sound, and where its files live.
///
/// The models are not part of the app. They are used when their compiled files are in the
/// library's folder; without them sound is recorded but not written down, and it waits.
nonisolated enum TranscriptionModel {
    /// Names the model that wrote a text, stored with it: Cohere Transcribe 2 Nano.
    static let identifier = "cohere-transcribe-2-nano"

    static let encoderName = "cohere_encoder_v3.mlmodelc"
    static let decoderName = "cohere_decoder_cache_external_v4.mlmodelc"
    static let vocabularyName = "vocab.json"
    /// The heads that time the words, and the tokenizer that spells the text for them.
    static let alignmentHeadName = "cohere_alignment_head.mlmodelc"
    static let alignmentTokenizerName = "alignment_tokenizer.json"

    /// The models as files on disk. No source publishes them in the form the app takes.
    static var package: ModelPackage {
        ModelPackage(
            identifier: identifier,
            productNames: [encoderName, decoderName, vocabularyName, alignmentHeadName, alignmentTokenizerName],
            download: nil
        )
    }
}
