import CoreML
import FluidAudio
import Foundation

/// Writes down speech with Cohere Transcribe 2 Nano, run on the Neural Engine through
/// FluidAudio. The model finds the language by itself, among the fourteen it knows. It
/// decodes as the model is published: greedy, with no penalty on repeated words, and each
/// window stops at the model's own token budget.
nonisolated final class CohereTranscriber: Transcriber {
    /// Where the encoder and the decoder run. On the Neural Engine the 8-bit encoder takes
    /// about 30 MB and a small part of the energy that the 16-bit encoder takes on the
    /// graphics processor (about 450 MB there), and writes the same words within a fraction
    /// of a point of error rate. Set here, not left to FluidAudio's default, which can change
    /// between its versions.
    private static let computeUnits: MLComputeUnits = .cpuAndNeuralEngine

    private let pipeline = CoherePipeline()
    private let models: CoherePipeline.LoadedModels

    /// Loads the model from its folder.
    init(directory: URL) async throws {
        models = try await CoherePipeline.loadModels(
            encoderDir: directory, decoderDir: directory, vocabDir: directory, model: .transcribe2Nano,
            decoderVariant: .v4, encoderComputeUnits: Self.computeUnits, decoderComputeUnits: Self.computeUnits,
            wordTimestamps: false
        )
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        let result = try await pipeline.transcribe(
            audio: samples, models: models, language: nil, transcriptMode: .verbatim
        )
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
