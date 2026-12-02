import Foundation
import Testing
@testable import MaagicalCore

@Suite("TranscriptionHints")
struct TranscriptionHintsTests {
    @Test func contextComesFirstAndRepeatsAreDropped() {
        let terms = TranscriptionHints.terms(context: "Keller & Partner, Frau Stürmer\nGLE", vocabulary: ["gle", "Maagical"])
        #expect(terms == ["Keller & Partner", "Frau Stürmer", "GLE", "Maagical"])
    }

    @Test func emptyContextIsJustTheVocabulary() {
        #expect(TranscriptionHints.terms(context: "  ", vocabulary: [" Maagical "]) == ["Maagical"])
    }

    @Test func scribeKeytermsFollowTheAPILimits() {
        let long = String(repeating: "a", count: 51)
        let keyterms = TranscriptionHints.scribeKeyterms([
            "Keller  Partner", "[GLE]", long, "one two three four five six", "keller partner", "<>", "Global Law Experts",
        ])
        #expect(keyterms == ["Keller Partner", "GLE", "Global Law Experts"])
    }

    @Test func scribeKeytermsStopAtTheCap() {
        let many = (1...150).map { "Term \($0)" }
        #expect(TranscriptionHints.scribeKeyterms(many).count == TranscriptionHints.maxKeyterms)
    }

    @Test func whisperPromptJoinsTermsAndCutsAtAWholeTerm() {
        #expect(TranscriptionHints.whisperPrompt([]) == nil)
        #expect(TranscriptionHints.whisperPrompt(["Keller & Partner", " GLE \n"]) == "Keller & Partner, GLE")
        let many = (1...200).map { "Name\($0)" }
        let prompt = try? #require(TranscriptionHints.whisperPrompt(many))
        #expect((prompt?.count ?? 0) <= TranscriptionHints.maxPromptCharacters)
        #expect(prompt?.hasSuffix(",") == false)
    }

    @Test func whisperRequestCarriesThePrompt() {
        let audio = RecordedAudio(pcm16: Data(repeating: 0, count: 64))
        let request = OpenAITranscriber.buildRequest(audio: audio, language: "de-DE", model: "whisper-large-v3",
                                                     baseURL: OpenAITranscriber.groqBaseURL, apiKey: "k", prompt: "Keller & Partner")
        let body = String(decoding: request.httpBody!, as: UTF8.self)
        #expect(body.contains("name=\"prompt\"\r\n\r\nKeller & Partner\r\n"))
        #expect(body.contains("name=\"language\"\r\n\r\nde\r\n"))
        let none = OpenAITranscriber.buildRequest(audio: audio, language: nil, model: "whisper-large-v3",
                                                  baseURL: OpenAITranscriber.groqBaseURL, apiKey: "k")
        #expect(!String(decoding: none.httpBody!, as: UTF8.self).contains("name=\"prompt\""))
    }

    @Test func resolvedFileLanguageRespectsStoredChoiceAndFallbacks() {
        #expect(TranscriptionHints.resolvedFileLanguage(stored: "", dictationLanguage: "de-DE") == "")
        #expect(TranscriptionHints.resolvedFileLanguage(stored: "en-US", dictationLanguage: "de-DE") == "en-US")
        #expect(TranscriptionHints.resolvedFileLanguage(stored: "de", dictationLanguage: nil) == "de-DE")
        #expect(TranscriptionHints.resolvedFileLanguage(stored: "nl", dictationLanguage: nil) == "nl-NL")
        #expect(TranscriptionHints.resolvedFileLanguage(stored: nil, dictationLanguage: "fr-FR") == "fr-FR")
        #expect(TranscriptionHints.resolvedFileLanguage(stored: nil, dictationLanguage: nil) == "de-DE")
    }
}
