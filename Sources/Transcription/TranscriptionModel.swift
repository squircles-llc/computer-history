import Foundation

/// The models that transcribe speech in recorded sound, and where their files live: the echo
/// canceller, which takes the Mac's own sound out of the microphone's track, and the
/// transcriber.
///
/// The models are not part of the app. They are used when their files are in the library's
/// folder; without them sound is recorded but not transcribed, and it waits. They
/// count as one model: one identifier, one folder.
nonisolated enum TranscriptionModel {
    /// Names the models and their folder: Cohere Transcribe 2 Nano with DTLN-aec 512. What is
    /// transcribed with them is kept under its provenance, which begins with the identifier.
    static let identifier = "cohere-transcribe-2-nano"
    /// Names the echo canceller, stored with each sentence it cleaned the sound of.
    static let echoCancellerIdentifier = "dtln-aec-512"

    static let encoderName = "cohere_encoder_v3.mlmodelc"
    /// The decoder in 8 bits, and the model that computes once for a window what every one of
    /// the decoder's steps takes from the encoder (each layer's cross-attention keys and values).
    static let decoderName = "cohere_decoder_cache_external_v5_int8.mlmodelc"
    static let crossAttentionName = "cohere_cross_kv.mlmodelc"
    static let vocabularyName = "vocab.json"
    /// The heads that time the words, and the tokenizer that spells the text for them.
    static let alignmentHeadName = "cohere_alignment_head.mlmodelc"
    static let alignmentTokenizerName = "alignment_tokenizer.json"
    /// The echo canceller's two models (`DTLNEchoCanceller`).
    static let echoMaskName = "EchoMask.mlmodelc"
    static let echoBlockName = "EchoBlock.mlmodelc"

    private static let productNames = [
        encoderName, decoderName, crossAttentionName, vocabularyName, alignmentHeadName, alignmentTokenizerName, echoMaskName,
        echoBlockName,
    ]

    /// The models as files on disk.
    static var package: ModelPackage {
        ModelPackage(identifier: identifier, productNames: productNames, archives: [ModelRelease.transcription])
    }

    /// What makes the stored speech with the files installed in `directory`: every file of
    /// the models, run by the code of `SpeechIndexer.processingVersion`.
    static func provenance(in directory: URL) async throws -> Provenance {
        try await Provenance.make(
            identifier: identifier, products: productNames, in: directory, processingVersion: SpeechIndexer.processingVersion
        )
    }

    static func echoCanceller(in directory: URL) throws -> DTLNEchoCanceller {
        try DTLNEchoCanceller(
            identifier: echoCancellerIdentifier, maskModelURL: directory.appending(path: echoMaskName, directoryHint: .isDirectory),
            blockModelURL: directory.appending(path: echoBlockName, directoryHint: .isDirectory)
        )
    }
}
