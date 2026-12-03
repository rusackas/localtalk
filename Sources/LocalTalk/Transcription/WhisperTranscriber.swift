import Foundation
import WhisperKit

class WhisperTranscriber {
    private var whisper: WhisperKit?
    private(set) var isReady = false

    func load(model: String = TranscriptionSettings.modelName) async throws {
        // load: true is required. Without a modelFolder, WhisperKit's init only
        // downloads the model and defers loading (CoreML compile + ANE
        // specialization, which can take a while) to the first transcribe() call,
        // which left the first dictation stuck in "processing".
        let config = WhisperKitConfig(model: model, load: true)
        // Not ready while (re)loading, so the trigger key is ignored and the
        // status icon stays on the loading spinner. If a reload fails, keep
        // using the previously loaded model.
        isReady = false
        defer { isReady = whisper != nil }
        whisper = try await WhisperKit(config)
    }

    struct Segment {
        /// Cleaned text; empty if the segment was blank or a known hallucination.
        let text: String
        /// End time in seconds from the start of the recording.
        let end: Float
    }

    struct Word: Equatable {
        /// Trimmed word text, including any attached punctuation ("there,").
        let text: String
        /// Start/end in seconds from the start of the recording.
        let start: Float
        let end: Float
    }

    func transcribe(samples: [Float]) async throws -> String {
        try await transcribeSegments(samples: samples)
            .map(\.text)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Transcribes `samples`, skipping everything before `start` seconds. Used by
    /// live mode to re-transcribe only the not-yet-confirmed tail of a recording.
    func transcribeSegments(samples: [Float], from start: Float = 0) async throws -> [Segment] {
        try await run(samples: samples, from: start, wordTimestamps: false).map { segment in
            let text = Self.clean(segment.text)
            return Segment(text: Self.isNoise(text) ? "" : text, end: segment.end)
        }
    }

    /// Word-level transcription of the audio after `start` seconds, for live mode.
    /// Words from segments that are blank or known hallucinations are dropped.
    func transcribeWords(samples: [Float], from start: Float = 0) async throws -> [Word] {
        try await run(samples: samples, from: start, wordTimestamps: true).flatMap { segment -> [Word] in
            let text = Self.clean(segment.text)
            guard !text.isEmpty, !Self.isNoise(text) else { return [] }
            let words = segment.words ?? []
            return Self.spokenIndices(words.map(\.word)).compactMap { i in
                let word = Self.clean(words[i].word)
                return word.isEmpty ? nil : Word(text: word, start: words[i].start, end: words[i].end)
            }
        }
    }

    private func run(samples: [Float], from start: Float, wordTimestamps: Bool) async throws -> [TranscriptionSegment] {
        guard let whisper else { throw TranscriberError.notLoaded }
        let startSample = Int(start * Float(WhisperKit.sampleRate))
        guard samples.count - startSample > 1600 else { return [] }  // < 0.1s of audio

        var options = DecodingOptions(
            task: .transcribe,
            language: TranscriptionSettings.language.whisperCode,
            temperature: 0.0,
            skipSpecialTokens: true,
            suppressBlank: true,
            compressionRatioThreshold: 2.4,
            logProbThreshold: -1.0,
            noSpeechThreshold: 0.6
        )
        options.wordTimestamps = wordTimestamps
        if start > 0 { options.clipTimestamps = [start] }

        let results = try await whisper.transcribe(
            audioArray: Self.paddedForDecoding(samples, from: startSample), decodeOptions: options)
        return results.flatMap(\.segments)
    }

    /// WhisperKit never decodes a stretch of audio shorter than its
    /// `windowClipTime` (1 s): a quick "yes" or "no" came back as no segments at
    /// all, and so did the last word of a live dictation when under a second
    /// was left after the confirmed part. Trailing silence gets it past that
    /// check without changing what the model hears, since it pads every window
    /// with silence to 30 s anyway.
    static let minimumDecodeSamples = Int(1.5 * Double(WhisperKit.sampleRate))

    static func paddedForDecoding(_ samples: [Float], from startSample: Int = 0) -> [Float] {
        let missing = minimumDecodeSamples - (samples.count - startSample)
        guard missing > 0 else { return samples }
        return samples + [Float](repeating: 0, count: missing)
    }

    private static func clean(_ text: String) -> String {
        stripAnnotations(stripTokens(text))
    }

    /// Removes Whisper's descriptions of non-speech, which it writes for silence
    /// or noise at the edges of a recording: "[BLANK_AUDIO]", "[ Silence ]",
    /// "(keyboard clicking)", "*sigh*". Square brackets are always annotations.
    /// Parentheses and asterisks could be dictated text, so those only go when
    /// they open the segment or are all there is to it.
    static func stripAnnotations(_ text: String) -> String {
        var result = text.replacingOccurrences(of: #"\[[^\]]*\]"#, with: " ", options: .regularExpression)
        result = result.replacingOccurrences(of: #"^(\s*(\([^)]*\)|\*[^*]+\*))+\s*"#, with: "",
                                             options: .regularExpression)
        result = result.replacingOccurrences(of: #"\s+([.,!?;:])"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        // Punctuation left behind by an annotation is not a transcript.
        return result.contains(where: { $0.isLetter || $0.isNumber }) ? result : ""
    }

    /// Indices of the words that are speech, for word-level output where an
    /// annotation arrives split up ("[", "BLANK", "_AUDIO", "]").
    static func spokenIndices(_ words: [String]) -> [Int] {
        var depth = 0
        var kept: [Int] = []
        for (i, word) in words.enumerated() {
            let opens = word.filter { $0 == "[" }.count
            let closes = word.filter { $0 == "]" }.count
            if depth == 0 && opens == 0 && closes == 0 { kept.append(i) }
            depth = max(0, depth + opens - closes)
        }
        return kept
    }

    static func stripTokens(_ text: String) -> String {
        text.replacingOccurrences(of: #"<\|[^|>]+\|>"#, with: "", options: .regularExpression)
    }

    static func isNoise(_ text: String) -> Bool {
        let lowered = text.lowercased()
        let noisePatterns = ["thank you", "thanks for watching", "subscribe", "♪", "[music]", "(music)", "..."]
        if noisePatterns.contains(lowered) { return true }
        let words = lowered.split(separator: " ")
        return words.count >= 3 && Set(words).count == 1
    }
}

enum TranscriberError: Error {
    case notLoaded
}
