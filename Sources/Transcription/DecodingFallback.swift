import zlib

/// Decides whether a window is decoded again, the way Whisper does (Radford and others, 2022,
/// section 4.5, and `decode_with_fallback` in its `transcribe.py`): a window is decoded with
/// the likeliest token at each step first, and again with tokens drawn at a rising temperature
/// while its text compresses too well, which is how a decoder caught in a loop writes, or the
/// model was not sure of its tokens. The first complete decoding that passes is kept. When
/// none passes, complete readings are preferred, and the one kept is chosen as faster-whisper chooses it (`generate_with_fallback` in its
/// `transcribe.py`): the decoding the model was surest of among those that do not compress
/// too well, or among all when every one does. Nothing is dropped. The values are Whisper's.
///
/// Neither sign alone tells a loop from speech, and a text is never left out for them: a
/// speaker who repeats a sentence compresses as well as a loop does, every decoding of such a
/// window fails, and the surest of them is most often the first.
nonisolated enum DecodingFallback {
    /// The temperatures a window is decoded at, in order; 0 takes the likeliest token.
    static let temperatures: [Float] = [0, 0.2, 0.4, 0.6, 0.8, 1]
    /// The most a text's bytes may shrink under zlib.
    static let compressionRatioLimit = 2.4
    /// The least the mean log-probability of a decoding's tokens may be.
    static let averageLogProbabilityLimit: Float = -1

    /// The shorter, pause-aligned chunks used by the Cohere pipeline.
    private static let retryLength = Int(CohereAsrConfig.pauseChunkSeconds) * SoundTrack.sampleRate
    private static let retrySearch = Int(CohereAsrConfig.pauseSearchSeconds) * SoundTrack.sampleRate

    /// A decoder that filled its token cache can lose the end even when the text it
    /// returned passed both checks. Give each shorter stretch its own token budget.
    /// Each is at most `retryLength`, so this can split a window only once.
    static func transcript(
        in samples: [Float], _ decode: (_ samples: [Float], _ temperature: Float) async throws -> Transcript
    ) async rethrows -> Transcript {
        var failed: [Transcript] = []
        var triedShorter = false
        for temperature in temperatures {
            let attempt = try await decode(samples, temperature)
            if passes(attempt) { return attempt }
            failed.append(attempt)
            if attempt.reachedTokenLimit && samples.count > retryLength && !triedShorter {
                triedShorter = true
                let shorter = try await readShorterWindows(in: samples, decode)
                // Silence in every piece gives no evidence for the words in the
                // original reading. Keep trying the original at the next temperature.
                if !shorter.text.isEmpty { return shorter }
            }
        }
        let complete = failed.filter { !$0.reachedTokenLimit }
        let readings = complete.isEmpty ? failed : complete
        let loose = readings.filter { compressionRatio(of: $0.text) <= compressionRatioLimit }
        // Of equals the first, the lowest temperature, as Python's `max` gives.
        let candidates = loose.isEmpty ? readings : loose
        var kept = candidates[0]
        for transcript in candidates.dropFirst() where transcript.averageLogProbability > kept.averageLogProbability {
            kept = transcript
        }
        return kept
    }

    /// The pieces are decoded independently, including their own temperature
    /// retries. Their word times must still be relative to the original window.
    private static func readShorterWindows(
        in samples: [Float], _ decode: (_ samples: [Float], _ temperature: Float) async throws -> Transcript
    ) async rethrows -> Transcript {
        var texts: [String] = []
        var words: [Transcript.Word] = []
        var reachedLimit = false
        var remaining = samples[...]
        while let count = TranscriptionWindows.next(in: remaining, isComplete: true, length: retryLength, search: retrySearch) {
            let offset = Double(remaining.startIndex) / Double(SoundTrack.sampleRate)
            let part = remaining.prefix(count)
            remaining = remaining.dropFirst(count)
            guard !SoundGate.isDigitalSilence(part) else { continue }
            let piece = try await transcript(in: Array(part), decode)
            if !piece.text.isEmpty { texts.append(piece.text) }
            words += piece.words.map { Transcript.Word(text: $0.text, start: $0.start + offset, end: $0.end + offset) }
            if piece.reachedTokenLimit { reachedLimit = true }
        }
        // Match the pipeline's pause-aligned join. A cut need not end a sentence.
        let separator = texts.allSatisfy(CoherePipeline.looksSpaceless) ? "" : " "
        return Transcript(text: texts.joined(separator: separator), words: words, reachedTokenLimit: reachedLimit)
    }

    static func passes(_ transcript: Transcript) -> Bool {
        !transcript.reachedTokenLimit && compressionRatio(of: transcript.text) <= compressionRatioLimit
            && transcript.averageLogProbability >= averageLogProbabilityLimit
    }

    /// The length of the text's UTF-8 bytes over their length as zlib compresses them at its
    /// default level, the stream's header and checksum counted, as Python's `zlib.compress` does.
    static func compressionRatio(of text: String) -> Double {
        let bytes = Array(text.utf8)
        var length = compressBound(uLong(bytes.count))
        var compressed = [UInt8](repeating: 0, count: Int(length))
        guard compress2(&compressed, &length, bytes, uLong(bytes.count), Z_DEFAULT_COMPRESSION) == Z_OK, length > 0 else { return 0 }
        return Double(bytes.count) / Double(length)
    }
}
