import AVFoundation
import Foundation
@testable import App

/// The provenance tests store speech under.
nonisolated let testSpeechProvenance = Provenance(identifier: "test", digest: String(repeating: "0", count: 64), processingVersion: 1)

extension Library {
    /// Stores `speech` as what one window over the whole of a complete sound holds, under
    /// `testSpeechProvenance`, and notes the sound transcribed.
    func storeTestSpeech(_ speech: [HeardSpeech], forSound soundID: Int64, deviceID: Int64) throws {
        try prepareSpeech(for: testSpeechProvenance)
        guard let sound = try soundsAwaitingText(limit: .max).first(where: { $0.id == soundID }), let end = sound.endDate else { return }
        let length = Int(end.timeIntervalSince(sound.startDate) * Double(SoundTrack.sampleRate))
        try setSpeech(speech, in: 0..<length, of: sound, deviceID: deviceID, provenance: testSpeechProvenance, source: "test")
        try setTextState(.read, forSound: sound, provenance: testSpeechProvenance)
    }
}

extension Library {
    /// Records a complete sound of one track from `start`: `samples`, written in pieces of a
    /// second as the recorder writes them.
    @discardableResult
    func recordTestSound(_ track: SoundTrack, at start: Date, samples: [Float]) async throws -> SoundRecord {
        let sound = try beginSound(track, at: start)
        let writer = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
        for first in stride(from: 0, to: samples.count, by: SoundTrack.sampleRate) {
            try await writer.append(Array(samples[first..<min(first + SoundTrack.sampleRate, samples.count)]))
        }
        let byteCount = try await writer.finish()
        let end = start.addingTimeInterval(Double(samples.count) / Double(SoundTrack.sampleRate))
        try endSound(id: sound.id, at: end, byteCount: byteCount)
        return SoundRecord(id: sound.id, track: track, relativePath: sound.relativePath, startDate: start, endDate: end)
    }
}

extension Library {
    /// Writes a file as an earlier version wrote one: two or three tracks, what the Mac played with
    /// every app together, then the microphones', then optionally what this app played.
    static func recordEarlierFile(at location: LibraryLocation, start: Date, played: [Float], heard: [Float], playback: [Float]? = nil) async throws -> String {
        let rate = SoundTrack.sampleRate
        let path = location.soundRelativePath(id: 1, startDate: start)
        let url = location.soundURL(relativePath: path)
        let tracks = [played, heard] + (playback.map { [$0] } ?? [])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let receivers = tracks.map { _ in
            writer.inputReceiver(for: AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: SoundFileWriter.bitRate,
            ]))
        }
        let format = try CMAudioFormatDescription(audioStreamBasicDescription: AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        ))
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for (receiver, samples) in zip(receivers, tracks) {
            let buffer = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(
                audioDataBuffer: CMReadOnlyDataBlockBuffer(samples.withUnsafeBufferPointer { Data(buffer: $0) }), formatDescription: format,
                sampleCount: samples.count, presentationTimeStamp: .zero
            )
            try await receiver.append(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(buffer))
            receiver.finish()
        }
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(played.count), timescale: CMTimeScale(rate)))
        await writer.finishWriting()
        let byteCount = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let database = try SQLiteDatabase(url: location.databaseURL)
        try Library.migrate(database, at: location, through: "importedOfEveryDeviceLeftOutWhilePaused", device: DeviceIdentity(identifier: "example", model: "Test1,1"))
        try database.run(
            "INSERT INTO sound (id, relativePath, startDate, endDate, byteCount, textState) VALUES (1, ?, ?, ?, ?, 0)",
            path, start, start.addingTimeInterval(Double(played.count) / Double(rate)), byteCount
        )
        return path
    }
}
