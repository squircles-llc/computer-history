import Foundation
@testable import App

/// The provenance tests store speech under.
nonisolated let testSpeechProvenance = Provenance(identifier: "test", digest: String(repeating: "0", count: 64), processingVersion: 1)

extension Library {
    /// Stores `speech` as what one window over the whole of a complete sound holds on each
    /// track, under `testSpeechProvenance`, and notes the sound transcribed.
    func storeTestSpeech(_ speech: [HeardSpeech], forSound soundID: Int64, deviceID: Int64) throws {
        try prepareSpeech(for: testSpeechProvenance)
        guard let sound = try soundsAwaitingText(limit: .max).first(where: { $0.id == soundID }), let end = sound.endDate else { return }
        let length = Int(end.timeIntervalSince(sound.startDate) * Double(SoundTrack.sampleRate))
        for track in SoundTrack.allCases {
            try setSpeech(
                speech.filter { $0.track == track }, in: TranscribedWindow(track: track, range: 0..<length, state: .read), of: sound,
                deviceID: deviceID, provenance: testSpeechProvenance, source: "test"
            )
        }
        try finishSpeech(forSound: soundID, provenance: testSpeechProvenance)
    }
}
