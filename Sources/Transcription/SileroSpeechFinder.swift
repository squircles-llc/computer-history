import CoreML
import FluidAudio
import Foundation

/// Finds speech with Silero VAD, run through FluidAudio, with the settings Silero publishes
/// as its defaults. The model is small and made for the processor, which is where it runs:
/// the Neural Engine cannot take its 256-sample filter and leaves the transcription model
/// the Neural Engine to itself.
nonisolated final class SileroSpeechFinder: SpeechFinder {
    private let manager: VadManager

    /// Loads the detector from its compiled model.
    init(modelURL: URL) async throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let model = try await MLModel.load(contentsOf: modelURL, configuration: configuration)
        manager = VadManager(config: VadConfig(defaultThreshold: 0.5, computeUnits: .cpuOnly), vadModel: model)
    }

    func speech(in samples: [Float], longest: Int) async throws -> [Range<Int>] {
        let segmentation = VadSegmentationConfig(
            minSpeechDuration: 0.25, minSilenceDuration: 0.1,
            maxSpeechDuration: Double(longest) / Double(SoundTrack.sampleRate), speechPadding: 0.03
        )
        let rate = SoundTrack.sampleRate
        return try await manager.segmentSpeech(samples, config: segmentation).compactMap { segment in
            let range = segment.startSample(sampleRate: rate)..<min(segment.endSample(sampleRate: rate), samples.count)
            return range.isEmpty ? nil : range
        }
    }
}
