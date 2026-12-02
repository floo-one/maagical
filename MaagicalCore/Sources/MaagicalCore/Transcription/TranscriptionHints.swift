import Foundation

/// Names and words a file transcript should expect (Transcribe File "Names to expect" plus the
/// vocabulary), shaped for each engine: Scribe key terms and the Whisper prompt. Without them
/// phone calls and memos lose proper nouns and company names.
public enum TranscriptionHints {
    /// Scribe takes up to 1,000; past 100 every request bills at least 20 s, and each one adds
    /// the same 20% surcharge, so 100 is plenty.
    public static let maxKeyterms = 100
    /// Scribe limits per key term.
    public static let maxKeytermCharacters = 50
    public static let maxKeytermWords = 5
    /// Whisper reads at most 224 tokens of prompt; names cost about 3 characters a token.
    public static let maxPromptCharacters = 600

    /// The context typed for this file first, then the vocabulary, without repeats.
    public static func terms(context: String, vocabulary: [String]) -> [String] {
        var seen = Set<String>()
        // One term per line or comma separated, like Preferences.parseVocabulary (main actor).
        let typed = context.split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let vocab = vocabulary.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return (typed + vocab).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// Key terms Scribe accepts: no `<>{}[]\`, at most 50 characters and 5 words; the rest is dropped.
    public static func scribeKeyterms(_ terms: [String]) -> [String] {
        let unsupported = Set("<>{}[]\\")
        var seen = Set<String>()
        var result: [String] = []
        for term in terms {
            let cleaned = String(term.filter { !unsupported.contains($0) })
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !cleaned.isEmpty, cleaned.count <= maxKeytermCharacters,
                  cleaned.split(separator: " ").count <= maxKeytermWords,
                  seen.insert(cleaned.lowercased()).inserted else { continue }
            result.append(cleaned)
            if result.count == maxKeyterms { break }
        }
        return result
    }

    /// The terms as one comma-separated line, cut at a whole term; nil when there are none.
    public static func whisperPrompt(_ terms: [String]) -> String? {
        var prompt = ""
        for term in terms {
            let cleaned = term.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !cleaned.isEmpty else { continue }
            let next = prompt.isEmpty ? cleaned : prompt + ", " + cleaned
            guard next.count <= maxPromptCharacters else { break }
            prompt = next
        }
        return prompt.isEmpty ? nil : prompt
    }

    /// Resolves the initial language for Transcribe File from UserDefaults and Dictation's setting.
    /// Accepts 2-letter ISO codes ("de" -> "de-DE") and falls back to Dictation's language or
    /// German so calls are not misdetected as English.
    public static func resolvedFileLanguage(stored: String?, dictationLanguage: String?) -> String {
        if let stored {
            if stored.isEmpty { return "" }
            if let match = matchFileLanguage(stored) { return match }
        }
        if let dictationLanguage, let match = matchFileLanguage(dictationLanguage) {
            return match
        }
        return "de-DE"
    }

    private static func matchFileLanguage(_ code: String) -> String? {
        if let exact = ModelOptions.fileTranscriptionLanguages.first(where: { $0.id == code }) {
            return exact.id
        }
        guard let iso = OpenAITranscriber.isoLanguage(code) else { return nil }
        return ModelOptions.fileTranscriptionLanguages.first(where: { OpenAITranscriber.isoLanguage($0.id) == iso })?.id
    }
}
