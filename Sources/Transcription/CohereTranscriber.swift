import CoreML
import Foundation

/// Transcribes speech with Cohere Transcribe 2 Nano, run on the Neural Engine by the
/// pipeline in `Packages/FluidAudioCohere`. The model finds the language by itself, among
/// the fourteen it knows. It decodes as the model is published, with no penalty on repeated
/// words, and each window stops at the model's own token budget. The model's word time heads
/// then time each word: a CTC head aligns the text on the encoder's frames, and a boundary
/// head moves each word's start and end to the 10 ms frame it prefers, as Cohere's processor
/// does.
nonisolated final class CohereTranscriber: Transcriber {
    /// Where the encoder and the decoder run. On the Neural Engine the 8-bit encoder takes
    /// about 30 MB and a small part of the energy that the 16-bit encoder takes on the
    /// graphics processor (about 450 MB there), and writes the same words within a fraction
    /// of a point of error rate. Set here, not left to the pipeline's default.
    private static let computeUnits: MLComputeUnits = .cpuAndNeuralEngine
    /// Where the word time heads run. They are 32-bit: on the processor they take about 25 ms
    /// a window and 90 MB; on the graphics processor as long and about 560 MB; set for the
    /// Neural Engine, Core ML runs most of them on the processor in pieces, about 4 s a window.
    private static let alignmentComputeUnits: MLComputeUnits = .cpuOnly

    /// The decoder in 8 bits, half the size of the 16-bit one. Both take the cross-attention
    /// keys and values computed once a window, where the decoder before them computed them
    /// again for every token.
    static let decoderVariant: CoherePipeline.DecoderVariant = .v5Int8

    /// What the draws at a temperature above 0 start from: a fixed value, so that the same
    /// samples give the same text each time they are transcribed.
    private static let seed: UInt64 = 0

    private let pipeline = CoherePipeline()
    private let models: CoherePipeline.LoadedModels

    /// Loads the model from its folder.
    init(directory: URL) async throws {
        models = try await CoherePipeline.loadModels(
            encoderDir: directory, decoderDir: directory, vocabDir: directory, model: .transcribe2Nano,
            decoderVariant: Self.decoderVariant, encoderComputeUnits: Self.computeUnits, decoderComputeUnits: Self.computeUnits,
            wordTimestamps: true, alignmentComputeUnits: Self.alignmentComputeUnits
        )
    }

    func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
        let result = try await pipeline.transcribe(
            audio: samples, models: models, language: nil, transcriptMode: .verbatim, temperature: temperature, seed: Self.seed
        )
        return Transcript(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            words: (result.wordTimings ?? []).map { Transcript.Word(text: $0.word, start: $0.startTime, end: $0.endTime) },
            averageLogProbability: result.averageLogProb ?? 0, reachedTokenLimit: result.cappedWindows > 0
        )
    }
}
