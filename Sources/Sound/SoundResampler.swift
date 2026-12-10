import AVFoundation

/// Turns mono samples at a device's rate into mono samples at `SoundTrack.sampleRate`. It
/// keeps its filter's state from one buffer to the next, so a stream is resampled without
/// seams. The filter holds back the last few samples it was given until it knows what
/// follows them; `finish()` gives them when the stream ends.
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

    /// The samples of the stream so far that the filter can give.
    func resample(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        if inputRate == Double(SoundTrack.sampleRate) { return samples }
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return convert(input, inputFrames: samples.count)
    }

    /// Ends the stream: the samples the filter held back. The next samples given begin a
    /// new stream.
    func finish() -> [Float] {
        guard inputRate != Double(SoundTrack.sampleRate) else { return [] }
        defer { converter.reset() }
        return convert(nil, inputFrames: 0)
    }

    /// Runs the converter over one buffer, or to the end of the stream when there is none.
    private func convert(_ input: AVAudioPCMBuffer?, inputFrames: Int) -> [Float] {
        // Room for what the buffer gives and for what the filter held back.
        let capacity = AVAudioFrameCount((Double(inputFrames) * Double(SoundTrack.sampleRate) / inputRate).rounded(.up)) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        nonisolated(unsafe) var isGiven = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            guard let input, !isGiven else {
                status.pointee = input == nil ? .endOfStream : .noDataNow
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
