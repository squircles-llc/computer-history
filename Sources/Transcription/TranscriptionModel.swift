import Foundation

/// The models that find speech in recorded sound and write it down, and where their files
/// live. They count as one model: one identifier, one folder.
///
/// The models are not part of the app. They are used when their compiled files are in the
/// library's folder; without them sound is recorded but not written down, and it waits.
nonisolated enum TranscriptionModel {
    /// Names the model that wrote a text, stored with it. Cohere Transcribe 2 Nano, with
    /// Silero VAD to find the speech.
    static let identifier = "cohere-transcribe-2-nano"

    /// The longest stretch the model writes down at once, in seconds. Its encoder takes
    /// 35 seconds; a stretch ends in a pause before that.
    static let longestStretch: TimeInterval = 30

    static let encoderName = "cohere_encoder_v3.mlmodelc"
    static let decoderName = "cohere_decoder_cache_external_v4.mlmodelc"
    static let vocabularyName = "vocab.json"
    static let speechFinderName = "silero-vad-unified-256ms-v6.2.1.mlmodelc"

    /// The models as files on disk. No source publishes them in the form the app takes.
    static var package: ModelPackage {
        ModelPackage(identifier: identifier, productNames: [encoderName, decoderName, vocabularyName, speechFinderName], download: nil)
    }
}
