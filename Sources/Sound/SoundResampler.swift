import AVFoundation

/// Turns mono samples at a device's rate into mono samples at `SoundTrack.sampleRate`. It
/// keeps its filter's state from one buffer to the next, so a stream is resampled without
/// seams.
nonisolated final class SoundResampler {
    let inputRate: Double
    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat

    init?(inputRate: Double) {
        guard let inputFormat = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1),
              let outputFormat = AVAudioFormat(standardFormatWithSampleRate: Double(SoundTrack.sampleRate), channels: 1),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else { return nil }
        self.inputRate = inputRate
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.converter = converter
    }

    func resample(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        if inputRate == Double(SoundTrack.sampleRate) { return samples }
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let capacity = AVAudioFrameCount((Double(samples.count) * Double(SoundTrack.sampleRate) / inputRate).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        nonisolated(unsafe) var isGiven = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            guard !isGiven else {
                status.pointee = .noDataNow
                return nil
            }
            isGiven = true
            status.pointee = .haveData
            return input
        }
        guard error == nil else { return [] }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}
