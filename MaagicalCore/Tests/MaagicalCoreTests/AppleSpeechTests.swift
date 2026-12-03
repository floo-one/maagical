import AVFoundation
import Testing
@testable import MaagicalCore

@Suite("AppleSpeech: selection and rate")
struct AppleSpeechTests {
    let catalog = [
        AppleVoice(identifier: "com.apple.voice.compact.en-US.Samantha", language: "en-US", name: "Samantha"),
        AppleVoice(identifier: "com.apple.voice.compact.en-GB.Daniel", language: "en-GB", name: "Daniel"),
        AppleVoice(identifier: "com.apple.voice.compact.de-DE.Anna", language: "de-DE", name: "Anna"),
    ]

    @Test func presetVoiceWinsWhenInstalled() {
        let s = AppleSpeech.select(language: "en-US", presetVoices: ["en-US": "com.apple.voice.compact.en-GB.Daniel"], catalog: catalog, systemLanguage: "en-US")
        #expect(s == AppleSpeech.Selection(voiceIdentifier: "com.apple.voice.compact.en-GB.Daniel", language: "en-US", missing: false))
    }

    @Test func presetVoiceThatIsNotInstalledIsIgnored() {
        let s = AppleSpeech.select(language: "en-US", presetVoices: ["en-US": "gone"], catalog: catalog, systemLanguage: "en-US")
        #expect(s.voiceIdentifier == "com.apple.voice.compact.en-US.Samantha")
    }

    @Test func detectedPrimaryLanguageFindsARegionalVoice() {
        let s = AppleSpeech.select(language: "de", presetVoices: [:], catalog: catalog, systemLanguage: "en-US")
        #expect(s.voiceIdentifier == "com.apple.voice.compact.de-DE.Anna")
        #expect(s.missing == false)
    }

    @Test func noVoiceForLanguageFallsToSystemDefaultAndSaysSo() {
        let s = AppleSpeech.select(language: "fr-FR", presetVoices: [:], catalog: catalog, systemLanguage: "en-US")
        #expect(s == AppleSpeech.Selection(voiceIdentifier: nil, language: "fr-FR", missing: true))
        #expect(AppleSpeech.missingVoiceNotice(for: "fr-FR").hasPrefix("No "))
        #expect(AppleSpeech.missingVoiceNotice(for: "fr-FR").hasSuffix(" voice installed"))
    }

    @Test func nilLanguageUsesTheSystemLanguage() {
        let s = AppleSpeech.select(language: nil, presetVoices: [:], catalog: catalog, systemLanguage: "de-DE")
        #expect(s.language == "de-DE")
        #expect(s.voiceIdentifier == "com.apple.voice.compact.de-DE.Anna")
    }

    @Test func rateScalesTheDefaultAndClamps() {
        #expect(AppleSpeech.rate(for: 1.0) == AVSpeechUtteranceDefaultSpeechRate)
        #expect(AppleSpeech.rate(for: 1.5) == min(AVSpeechUtteranceDefaultSpeechRate * 1.5, AVSpeechUtteranceMaximumSpeechRate))
        #expect(AppleSpeech.rate(for: 0.0) == AVSpeechUtteranceMinimumSpeechRate)
        #expect(AppleSpeech.rate(for: 10.0) == AVSpeechUtteranceMaximumSpeechRate)
    }

    @MainActor
    @Test func missingVoiceEmitsANoticeBeforeSpeaking() async throws {
        struct EmptyCatalog: AppleVoiceCatalog {
            func voices() -> [AppleVoice] { [] }
            var systemLanguage: String { "en-US" }
        }
        let provider = AppleSpeechProvider(catalog: EmptyCatalog())
        let playback = provider.speak(SpeechRequest(text: "", voiceID: "ignored", language: "de-DE"))
        var events: [SpeechEvent] = []
        for try await e in playback.events { events.append(e) }
        #expect(events.first == .notice(AppleSpeech.missingVoiceNotice(for: "de-DE")))
        #expect(events.last == .finished, "empty text finishes immediately without the synthesizer")
    }

    @Test func noveltyAndLegacyRoboticVoicesNeverBeatModernAppleVoices() {
        // Mirrors macOS alphabetical order where Albert (novelty) and Eddy (Eloquence) precede Samantha.
        let macCatalog = [
            AppleVoice(identifier: "com.apple.speech.synthesis.voice.Albert", language: "en-US", name: "Albert", isNovelty: true),
            AppleVoice(identifier: "com.apple.speech.synthesis.voice.BadNews", language: "en-US", name: "Bad News", isNovelty: true),
            AppleVoice(identifier: "com.apple.eloquence.en-US.Eddy", language: "en-US", name: "Eddy"),
            AppleVoice(identifier: "com.apple.speech.synthesis.voice.Fred", language: "en-US", name: "Fred"),
            AppleVoice(identifier: "com.apple.voice.compact.en-US.Samantha", language: "en-US", name: "Samantha"),
        ]
        let exact = AppleSpeech.select(language: "en-US", presetVoices: [:], catalog: macCatalog, systemLanguage: "en-US")
        #expect(exact.voiceIdentifier == "com.apple.voice.compact.en-US.Samantha")

        let primaryOnly = AppleSpeech.select(language: "en", presetVoices: [:], catalog: macCatalog, systemLanguage: "de-DE")
        #expect(primaryOnly.voiceIdentifier == "com.apple.voice.compact.en-US.Samantha")
    }

    @Test func higherQualityVoicesBeatCompactDefaultVoices() {
        let mixed = [
            AppleVoice(identifier: "com.apple.voice.compact.en-US.Samantha", language: "en-US", name: "Samantha", quality: .default),
            AppleVoice(identifier: "com.apple.voice.enhanced.en-US.Samantha", language: "en-US", name: "Samantha (Enhanced)", quality: .enhanced),
            AppleVoice(identifier: "com.apple.voice.premium.en-US.Zoe", language: "en-US", name: "Zoe (Premium)", quality: .premium),
        ]
        let picked = AppleSpeech.select(
            language: "en",
            presetVoices: [:],
            catalog: mixed,
            systemLanguage: "en-US",
            defaultVoiceIdentifier: "com.apple.voice.compact.en-US.Samantha"
        )
        #expect(picked.voiceIdentifier == "com.apple.voice.premium.en-US.Zoe")
    }

    @Test func systemDefaultVoiceBreaksTiesAcrossRegionsEvenOnAnotherSystemLocale() {
        // Alphabetically Daniel (en-GB) precedes Samantha (en-US); macOS's default for "en" is Samantha.
        let english = [
            AppleVoice(identifier: "com.apple.speech.synthesis.voice.Albert", language: "en-US", name: "Albert", isNovelty: true),
            AppleVoice(identifier: "com.apple.voice.compact.en-GB.Daniel", language: "en-GB", name: "Daniel"),
            AppleVoice(identifier: "com.apple.eloquence.en-US.Eddy", language: "en-US", name: "Eddy"),
            AppleVoice(identifier: "com.apple.voice.compact.en-US.Samantha", language: "en-US", name: "Samantha"),
        ]
        let picked = AppleSpeech.select(
            language: "en",
            presetVoices: [:],
            catalog: english,
            systemLanguage: "de-DE",
            defaultVoiceIdentifier: "com.apple.voice.compact.en-US.Samantha"
        )
        #expect(picked.voiceIdentifier == "com.apple.voice.compact.en-US.Samantha")
    }

    @Test func explicitlyPinnedVoiceStillWinsEvenIfNovelty() {
        let macCatalog = [
            AppleVoice(identifier: "com.apple.speech.synthesis.voice.Albert", language: "en-US", name: "Albert", isNovelty: true),
            AppleVoice(identifier: "com.apple.voice.compact.en-US.Samantha", language: "en-US", name: "Samantha"),
        ]
        let picked = AppleSpeech.select(
            language: "en-US",
            presetVoices: ["en-US": "com.apple.speech.synthesis.voice.Albert"],
            catalog: macCatalog,
            systemLanguage: "en-US"
        )
        #expect(picked.voiceIdentifier == "com.apple.speech.synthesis.voice.Albert")
    }

    @Test func liveSystemVoiceCatalogSelectsNaturalVoicesNotNoveltyOrEloquence() throws {
        let system = SystemVoiceCatalog()
        let voices = system.voices()
        guard !voices.isEmpty else { return }

        var checked = 0
        for lang in ["en", "en-US", "de"] {
            let primary = lang.split(separator: "-").first.map(String.init)?.lowercased() ?? lang.lowercased()
            let hasNaturalForLang = voices.contains {
                let tag = $0.language.lowercased()
                let matches = tag == primary || tag.hasPrefix(primary + "-")
                let id = $0.identifier.lowercased()
                return matches && !$0.isNovelty
                    && !id.hasPrefix("com.apple.eloquence.")
                    && !id.hasPrefix("com.apple.speech.synthesis.voice.")
            }
            guard hasNaturalForLang else { continue }
            checked += 1

            let selection = AppleSpeech.select(
                language: lang,
                presetVoices: [:],
                catalog: voices,
                systemLanguage: system.systemLanguage,
                defaultVoiceIdentifier: system.defaultVoiceIdentifier(for: lang)
            )
            #expect(!selection.missing, "host has a natural voice for \(lang)")
            let id = try #require(selection.voiceIdentifier)
            let chosen = try #require(voices.first(where: { $0.identifier == id }))
            #expect(!chosen.isNovelty, "must not select novelty voice \(chosen.name) for \(lang)")
            #expect(!chosen.identifier.hasPrefix("com.apple.eloquence."), "must not select Eloquence voice \(chosen.name) for \(lang)")
            #expect(!chosen.identifier.hasPrefix("com.apple.speech.synthesis.voice."), "must not select legacy MacinTalk voice \(chosen.name) for \(lang)")
        }
        #expect(checked > 0, "expected macOS to have at least one natural English or German voice")
    }
}
