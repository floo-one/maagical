import Foundation
import Testing
@testable import MaagicalCore

@Suite("KeyHealth") @MainActor
struct KeyHealthTests {
    @Test func tracksFailuresInStableOrderAndClearsOnSuccess() {
        let health = KeyHealth(clock: FakeClock())
        var alerted: [SecretKey] = []
        health.onNewFailure = { alerted.append($0.key) }

        #expect(!health.hasFailures)
        #expect(health.state(for: .elevenLabs) == .unchecked)

        health.reportFailure(.groq, reason: "Invalid API key")
        health.reportFailure(.elevenLabs, reason: "Unauthorized")
        #expect(health.hasFailures)
        #expect(health.failedKeys.map(\.key) == [.elevenLabs, .groq], "stable apiKeys order")
        #expect(health.headline == "2 API keys failed")
        #expect(health.menuBarTitle == "2 keys failed")
        #expect(health.detailLine.contains("ElevenLabs, Groq"))
        #expect(health.recentAlert?.key == .elevenLabs)
        #expect(alerted == [.groq, .elevenLabs])

        // Succeeding on an unrelated key leaves the recent alert for the other failed key intact.
        health.reportSuccess(.groq)
        #expect(health.state(for: .groq) == .valid)
        #expect(health.failedKeys.map(\.key) == [.elevenLabs])
        #expect(health.headline == "ElevenLabs key failed")
        #expect(health.menuBarTitle == "Key failed")
        #expect(health.detailLine == "Unauthorized. Read and Smart Read won't work until you update it.")
        #expect(health.recentAlert?.key == .elevenLabs)

        health.reportSuccess(.elevenLabs)
        #expect(!health.hasFailures)
        #expect(health.state(for: .elevenLabs) == .valid)
        #expect(health.recentAlert == nil)
    }

    @Test func recentAlertAutoDismissesAfterAlertDuration() async {
        let clock = FakeClock()
        let health = KeyHealth(clock: clock)

        health.reportFailure(.anthropic, reason: "Anthropic rejected this key")
        #expect(health.recentAlert?.key == .anthropic)

        for _ in 0..<10 { await Task.yield() }
        clock.advance(by: KeyHealth.alertDuration)
        for _ in 0..<10 { await Task.yield() }

        #expect(health.recentAlert == nil)
        #expect(health.hasFailures, "the persistent failure stays until fixed")
    }

    @Test func checkingAndClearResetStateCleanly() {
        let health = KeyHealth(clock: FakeClock())
        health.markChecking(.anthropic)
        #expect(health.isCheckingAny)
        #expect(health.state(for: .anthropic) == .checking)

        health.finishChecking(.anthropic)
        #expect(!health.isCheckingAny)
        #expect(health.state(for: .anthropic) == .unchecked)

        health.reportFailure(.anthropic, reason: " ")
        #expect(health.failures[.anthropic]?.reason == "Anthropic rejected this key", "blank reason uses default")
        health.clear(.anthropic)
        #expect(!health.hasFailures)
        #expect(health.recentAlert == nil)
    }

    @Test func everyAPIKeyExposesDirectHTTPSGenerationURL() {
        #expect(SecretKey.elevenLabs.apiKeyURL?.absoluteString == "https://elevenlabs.io/app/developers/api-keys")
        #expect(SecretKey.anthropic.apiKeyURL?.absoluteString == "https://platform.claude.com/settings/keys")
        #expect(SecretKey.groq.apiKeyURL?.absoluteString == "https://console.groq.com/keys")
        #expect(SecretKey.googleRefreshToken.apiKeyURL == nil)
    }
}

@Suite("KeyValidator")
struct KeyValidatorTests {
    @Test func validatesElevenLabsIncludingMissingPermissions() async {
        let http = FakeHTTPClient()
        http.status = 200
        let valid = await KeyValidator.validate(key: .elevenLabs, value: "xi-good", http: http)
        #expect(valid == .valid)
        #expect(http.requests.last?.url?.absoluteString == "https://api.elevenlabs.io/v1/voices")
        #expect(http.requests.last?.value(forHTTPHeaderField: "xi-api-key") == "xi-good")

        // TTS-only key cannot list voices, but still speaks fine.
        http.status = 401
        http.body = Data(#"{"detail":{"status":"missing_permissions","message":"Missing voices_read"}}"#.utf8)
        let limited = await KeyValidator.validate(key: .elevenLabs, value: "xi-tts-only", http: http)
        #expect(limited == .valid)

        http.status = 401
        http.body = Data(#"{"detail":{"status":"invalid_api_key","message":"Invalid API key"}}"#.utf8)
        let invalid = await KeyValidator.validate(key: .elevenLabs, value: "xi-bad", http: http)
        #expect(invalid == .invalid(reason: "Invalid API key"))

        // Malformed prefix returns HTTP 400 (not 401) from ElevenLabs.
        http.status = 400
        http.body = Data(#"{"detail":{"type":"authentication_error","code":"invalid_api_key","message":"API key must start with 'sk_'.","status":"invalid_api_key_prefix"}}"#.utf8)
        let badPrefix = await KeyValidator.validate(key: .elevenLabs, value: "ELEVENLABS_API_KEY=sk_bad", http: http)
        #expect(badPrefix == .invalid(reason: "API key must start with 'sk_'."))

        http.status = 500
        http.body = Data()
        let serverError = await KeyValidator.validate(key: .elevenLabs, value: "xi-bad", http: http)
        #expect(serverError == .skipped)
    }

    @Test func validatesAnthropicAndGroqAndSkipsOfflineOrEmpty() async {
        let http = FakeHTTPClient()
        http.status = 200
        #expect(await KeyValidator.validate(key: .anthropic, value: "sk-ant-ok", http: http) == .valid)
        #expect(http.requests.last?.url?.absoluteString == "https://api.anthropic.com/v1/models")
        #expect(http.requests.last?.value(forHTTPHeaderField: "x-api-key") == "sk-ant-ok")
        #expect(http.requests.last?.value(forHTTPHeaderField: "anthropic-version") == AnthropicClient.apiVersion)

        http.status = 401
        http.body = Data(#"{"error":{"message":"invalid x-api-key"}}"#.utf8)
        #expect(await KeyValidator.validate(key: .anthropic, value: "sk-ant-bad", http: http) == .invalid(reason: "invalid x-api-key"))

        http.status = 200
        #expect(await KeyValidator.validate(key: .groq, value: "gsk-ok", http: http) == .valid)
        #expect(http.requests.last?.url?.absoluteString == "https://api.groq.com/openai/v1/models")
        #expect(http.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer gsk-ok")

        http.status = 403
        http.body = Data()
        #expect(await KeyValidator.validate(key: .groq, value: "gsk-bad", http: http) == .invalid(reason: "Groq rejected this key"))

        http.connectError = URLError(.notConnectedToInternet)
        #expect(await KeyValidator.validate(key: .groq, value: "gsk-ok", http: http) == .skipped)
        #expect(await KeyValidator.validate(key: .groq, value: "   ", http: http) == .skipped)
        #expect(await KeyValidator.validate(key: .googleRefreshToken, value: "tok", http: http) == .skipped)
    }

    @Test func anthropicSSEAuthErrorMapsToUnauthorized() async {
        let stream = FakeByteStreamClient()
        stream.lines = [#"data: {"type":"error","error":{"type":"authentication_error","message":"Invalid key"}}"#]
        let client = AnthropicClient(http: FakeHTTPClient(), stream: stream, secrets: FakeSecrets([.anthropic: "sk-bad"]))
        let ask = AskRequest(document: "Doc", question: "Why?", model: "claude-haiku-4-5", maxTokens: 200)
        await #expect(throws: SmartReadFailure.unauthorized) {
            for try await _ in client.ask(ask) {}
        }
    }
}

@Suite("Key failure callbacks") @MainActor
struct KeyCallbackTests {
    @Test func readSessionReportsElevenLabsAndAnthropicFailuresAndSuccesses() async {
        let h = SessionHarness()
        var failures: [SecretKey] = []
        var successes: [SecretKey] = []
        h.session.onKeyFailure = { key, _ in failures.append(key) }
        h.session.onKeySuccess = { successes.append($0) }

        h.session.hotkey(.read)
        await h.settle()
        h.elevenLabs.last?.fail(.unauthorized)
        await h.settle()
        #expect(failures == [.elevenLabs])

        h.session.hotkey(.read)
        await h.settle()
        h.elevenLabs.last?.emit(.started)
        await h.settle()
        #expect(successes == [.elevenLabs])
        h.session.stop()

        h.smartRead.result = .failure(.unauthorized)
        h.session.hotkey(.smartRead)
        await h.settle()
        #expect(failures == [.elevenLabs, .anthropic])

        h.smartRead.result = .success(SmartReadResponse(text: "Brief.", stopReason: .endTurn))
        h.session.hotkey(.smartRead)
        await h.settle()
        #expect(successes == [.elevenLabs, .anthropic])
        h.session.stop()
    }

    @Test func dictationSessionReportsGroqTranscriptionAndCleanupFailures() async {
        let recorder = FakeAudioRecorder()
        let accessibility = FakeAccessibility()
        let presets = FakePresets()
        let pasteboard = FakePasteboard()
        let clock = FakeClock()
        let transcriber = FakeTranscriber()
        let cleaner = ScriptedCleaner(error: CleanupFailure.unauthorized)

        let session = DictationSession(
            recorder: recorder,
            accessibility: accessibility,
            presets: presets,
            pasteboard: pasteboard,
            clock: clock,
            setup: {
                DictationSetup(
                    transcriber: FallbackTranscriber(primary: transcriber, fallback: nil, primaryName: "Groq"),
                    cleaner: cleaner
                )
            },
            stopReading: {},
            readIsCapturing: { false }
        )

        var failures: [SecretKey] = []
        var successes: [SecretKey] = []
        session.onKeyFailure = { key, _ in failures.append(key) }
        session.onKeySuccess = { successes.append($0) }

        // 1. Transcription 401 reports Groq failure.
        transcriber.result = .failure(.unauthorized)
        session.recordKeyDown()
        session.recordKeyUp()
        for _ in 0..<25 { await Task.yield() }
        #expect(failures == [.groq])

        // 2. Transcription succeeds, cleanup 401 still reports Groq failure even though raw text pastes.
        transcriber.result = .success(Transcription(text: "hello world", noSpeechProbabilities: [0.02]))
        session.recordKeyDown()
        session.recordKeyUp()
        for _ in 0..<30 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
        for _ in 0..<30 { await Task.yield() }
        #expect(successes == [.groq])
        #expect(failures == [.groq, .groq])
    }

    @Test func fileTranscriptionJobReportsAuthFailuresPerEngine() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("maagical-key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = TranscriptStore(directory: dir.appendingPathComponent("Transcripts"))

        let wav = dir.appendingPathComponent("sample.wav")
        try? Data(repeating: 0, count: 64).write(to: wav)

        var failures: [SecretKey] = []
        let job = FileTranscriptionJob(
            engines: {
                FileTranscriptionJob.Engines(
                    pieces: nil,
                    call: FailingWholeFile(error: TranscriptionFailure.unauthorized),
                    onDevice: nil,
                    summarizer: nil
                )
            },
            store: store,
            probe: { _ in AudioFileInfo(duration: 10, channels: 1, hasVideo: false) }
        )
        job.onKeyFailure = { key, _ in failures.append(key) }
        job.start(.init(file: wav, kind: .call))
        await job.waitUntilDone()
        #expect(failures == [.elevenLabs])
    }
}

private struct ScriptedCleaner: DictationCleaner {
    let error: Error
    func clean(_ transcript: String, vocabulary: [String]) async throws -> CleanupResponse {
        throw error
    }
}

private struct FailingWholeFile: FileTranscriber {
    let error: Error
    func transcribe(file: URL, options: FileTranscriptionOptions) async throws -> [SpeakerSegment] {
        throw error
    }
}
