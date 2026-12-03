import AVFoundation
import Foundation

/// One installed system voice, decoupled from AVSpeechSynthesisVoice for tests.
public struct AppleVoice: Sendable, Equatable {
    public enum Quality: Int, Sendable, Equatable, Comparable {
        case `default` = 1
        case enhanced = 2
        case premium = 3

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public let identifier: String
    /// BCP-47, e.g. "de-DE".
    public let language: String
    public let name: String
    public let quality: Quality
    /// Novelty voices (Albert, Bad News, Bells, Bubbles, Zarvox, …) reported by macOS.
    public let isNovelty: Bool

    public init(identifier: String, language: String, name: String,
                quality: Quality = .default, isNovelty: Bool = false) {
        self.identifier = identifier
        self.language = language
        self.name = name
        self.quality = quality
        self.isNovelty = isNovelty
    }
}

/// Installed voices and the system language, behind a protocol so selection is testable.
public protocol AppleVoiceCatalog: Sendable {
    func voices() -> [AppleVoice]
    var systemLanguage: String { get }
    /// macOS's preferred voice identifier for `language`, when known.
    func defaultVoiceIdentifier(for language: String) -> String?
}

public extension AppleVoiceCatalog {
    func defaultVoiceIdentifier(for language: String) -> String? { nil }
}

/// Installed system voices, read from macOS once per launch. `speechVoices()` costs
/// 50 to 130 ms per call (180 voices), so it must never run inside a view body or per read.
public struct SystemVoiceCatalog: AppleVoiceCatalog {
    public init() {}

    /// Lazily loaded on first use; `static let` initialization is thread-safe.
    private static let cached: [AppleVoice] = AVSpeechSynthesisVoice.speechVoices()
        .map {
            AppleVoice(
                identifier: $0.identifier,
                language: $0.language,
                name: $0.name,
                quality: Self.quality(of: $0.quality),
                isNovelty: $0.voiceTraits.contains(.isNoveltyVoice)
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    private static let cachedSystemLanguage = AVSpeechSynthesisVoice.currentLanguageCode()
    private static let defaultVoices = DefaultVoiceCache()

    public func voices() -> [AppleVoice] { Self.cached }
    public var systemLanguage: String { Self.cachedSystemLanguage }

    public func defaultVoiceIdentifier(for language: String) -> String? {
        Self.defaultVoices.identifier(for: language)
    }

    /// Warms the cache off the main thread so the first Settings open or Apple read is instant.
    public static func preload() {
        Task.detached(priority: .utility) { _ = cached; _ = cachedSystemLanguage }
    }

    private static func quality(of q: AVSpeechSynthesisVoiceQuality) -> AppleVoice.Quality {
        switch q {
        case .premium: return .premium
        case .enhanced: return .enhanced
        default: return .default
        }
    }
}

/// Thread-safe cache for `AVSpeechSynthesisVoice(language:)`, avoiding repeated system lookups.
private final class DefaultVoiceCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: String?] = [:]

    func identifier(for language: String) -> String? {
        let key = language.lowercased()
        if let hit = lock.withLock({ cache[key] }) { return hit }
        let id = AVSpeechSynthesisVoice(language: language)?.identifier
        lock.withLock { cache[key] = id }
        return id
    }
}

/// Pure selection and mapping rules (design: Speed, Language, D7).
public enum AppleSpeech {
    /// AVSpeechUtterance.rate from the preset multiplier: default rate times speed, clamped.
    public static func rate(for speed: Double) -> Float {
        let raw = AVSpeechUtteranceDefaultSpeechRate * Float(speed)
        return min(max(raw, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    public struct Selection: Equatable, Sendable {
        /// nil = let the synthesizer use the system default voice.
        public let voiceIdentifier: String?
        public let language: String
        /// True when no installed voice matches the language.
        public let missing: Bool
    }

    /// Precedence: preset's voice for the language, then the best natural installed voice for
    /// that language (exact tag, then same primary subtag — avoiding novelty and legacy robotic
    /// voices and preferring higher quality and macOS's default), else system default with `missing`.
    public static func select(
        language: String?,
        presetVoices: [String: String],
        catalog: [AppleVoice],
        systemLanguage: String,
        defaultVoiceIdentifier: String? = nil
    ) -> Selection {
        let language = language ?? systemLanguage
        let primary = language.split(separator: "-").first.map(String.init)?.lowercased() ?? language.lowercased()

        if let pinned = presetVoices[language] ?? presetVoices[primary], catalog.contains(where: { $0.identifier == pinned }) {
            return Selection(voiceIdentifier: pinned, language: language, missing: false)
        }
        let exact = catalog.filter { $0.language.lowercased() == language.lowercased() }
        if let best = bestVoice(in: exact, systemLanguage: systemLanguage, defaultVoiceIdentifier: defaultVoiceIdentifier) {
            return Selection(voiceIdentifier: best.identifier, language: language, missing: false)
        }
        let sameLanguage = catalog.filter {
            let tag = $0.language.lowercased()
            return tag == primary || tag.hasPrefix(primary + "-")
        }
        if let best = bestVoice(in: sameLanguage, systemLanguage: systemLanguage, defaultVoiceIdentifier: defaultVoiceIdentifier) {
            return Selection(voiceIdentifier: best.identifier, language: language, missing: false)
        }
        return Selection(voiceIdentifier: nil, language: language, missing: true)
    }

    /// Picks the most natural voice from `candidates`, preserving catalog order on ties.
    private static func bestVoice(in candidates: [AppleVoice], systemLanguage: String, defaultVoiceIdentifier: String?) -> AppleVoice? {
        candidates.enumerated().max { lhs, rhs in
            let l = rank(lhs.element, systemLanguage: systemLanguage, defaultVoiceIdentifier: defaultVoiceIdentifier)
            let r = rank(rhs.element, systemLanguage: systemLanguage, defaultVoiceIdentifier: defaultVoiceIdentifier)
            if l != r { return l < r }
            return lhs.offset > rhs.offset
        }?.element
    }

    private struct VoiceRank: Comparable {
        /// 3 = modern Apple/Siri voice, 2 = legacy robotic (Eloquence/MacinTalk), 1 = novelty (Albert, Zarvox, …).
        let naturalness: Int
        /// Premium (3) > Enhanced (2) > Default (1).
        let quality: Int
        /// macOS's own preferred voice for the requested language (`AVSpeechSynthesisVoice(language:)`).
        let isSystemDefault: Int
        /// Matches the user's regional system language (e.g. en-US over en-GB when language is "en").
        let matchesSystemRegion: Int
        /// Compact voices over super-compact voices when everything else ties.
        let isNotSuperCompact: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.naturalness, lhs.quality, lhs.isSystemDefault, lhs.matchesSystemRegion, lhs.isNotSuperCompact)
                < (rhs.naturalness, rhs.quality, rhs.isSystemDefault, rhs.matchesSystemRegion, rhs.isNotSuperCompact)
        }
    }

    private static func rank(_ voice: AppleVoice, systemLanguage: String, defaultVoiceIdentifier: String?) -> VoiceRank {
        let id = voice.identifier.lowercased()
        let naturalness: Int
        if voice.isNovelty {
            naturalness = 1
        } else if id.hasPrefix("com.apple.eloquence.") || id.hasPrefix("com.apple.speech.synthesis.voice.") {
            naturalness = 2
        } else {
            naturalness = 3
        }
        return VoiceRank(
            naturalness: naturalness,
            quality: voice.quality.rawValue,
            isSystemDefault: voice.identifier == defaultVoiceIdentifier ? 1 : 0,
            matchesSystemRegion: voice.language.lowercased() == systemLanguage.lowercased() ? 1 : 0,
            isNotSuperCompact: id.contains(".super-compact.") ? 0 : 1
        )
    }

    public static func missingVoiceNotice(for language: String) -> String {
        let name = Locale.current.localizedString(forLanguageCode: String(language.split(separator: "-").first ?? Substring(language))) ?? language
        return "No \(name) voice installed"
    }
}

/// Apple voices through AVSpeechSynthesizer. Speaks directly (not through the AudioPlayer);
/// cancel is stopSpeaking(.immediate) (design: Read flow, R2-12).
@MainActor
public final class AppleSpeechProvider: SpeechProvider {
    private let catalog: any AppleVoiceCatalog

    public init(catalog: any AppleVoiceCatalog = SystemVoiceCatalog()) {
        self.catalog = catalog
    }

    public func speak(_ request: SpeechRequest) -> any SpeechPlayback {
        let resolvedLanguage = request.language ?? catalog.systemLanguage
        let selection = AppleSpeech.select(
            language: request.language,
            presetVoices: request.appleVoiceByLanguage,
            catalog: catalog.voices(),
            systemLanguage: catalog.systemLanguage,
            defaultVoiceIdentifier: catalog.defaultVoiceIdentifier(for: resolvedLanguage)
        )
        let text = Sentences.suffix(of: request.text, from: request.startOffset)
        let playback = ApplePlayback(startOffset: request.startOffset)
        if selection.missing {
            playback.notify(AppleSpeech.missingVoiceNotice(for: selection.language))
        }
        playback.start(text: text, voiceIdentifier: selection.voiceIdentifier, rate: AppleSpeech.rate(for: request.speed))
        return playback
    }
}

@MainActor
final class ApplePlayback: NSObject, SpeechPlayback, AVSpeechSynthesizerDelegate {
    let events: AsyncThrowingStream<SpeechEvent, Error>
    private let continuation: AsyncThrowingStream<SpeechEvent, Error>.Continuation
    private let synthesizer = AVSpeechSynthesizer()
    private let startOffset: Int
    private var cancelled = false

    init(startOffset: Int) {
        self.startOffset = startOffset
        var c: AsyncThrowingStream<SpeechEvent, Error>.Continuation!
        events = AsyncThrowingStream { c = $0 }
        continuation = c
        super.init()
        synthesizer.delegate = self
    }

    func notify(_ text: String) { continuation.yield(.notice(text)) }

    func start(text: String, voiceIdentifier: String?, rate: Float) {
        guard !text.isEmpty else {
            continuation.yield(.finished)
            continuation.finish()
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = rate
        if let id = voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: id) {
            utterance.voice = voice
        }
        synthesizer.speak(utterance)
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        synthesizer.stopSpeaking(at: .immediate)
        continuation.finish()
    }

    func pause() { synthesizer.pauseSpeaking(at: .immediate) }
    func resume() { synthesizer.continueSpeaking() }

    // Delegate callbacks are not guaranteed on the main actor; hop explicitly.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in self.emit(.started) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        let offset = range.location
        Task { @MainActor in self.emit(.progress(characterOffset: self.startOffset + offset)) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.emit(.finished)
            self.continuation.finish()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.continuation.finish() }
    }

    private func emit(_ event: SpeechEvent) {
        guard !cancelled else { return }
        continuation.yield(event)
    }
}
