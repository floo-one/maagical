// The eight seams between MaagicalCore and the outside world (design D3, D4, D10).
// The app target's LiveServices supplies the real implementations; MaagicalCoreTests
// supplies in-memory fakes. Nothing in MaagicalCore imports AppKit outside these seams.

import Foundation

// MARK: - Identity

/// Identifies one read from hotkey press to idle. Every provider callback carries the
/// session it belongs to and is dropped if it does not match the current one.
public struct SessionID: Hashable, Sendable {
    public let raw: UUID
    public init() { raw = UUID() }
}

/// The app that was frontmost when the hotkey fired (design D8). Frozen for the whole
/// session so an app switch during a wait cannot change the preset or the capture target.
public struct FrontmostApp: Hashable, Sendable {
    public let pid: pid_t
    public let bundleID: String?
    public init(pid: pid_t, bundleID: String?) {
        self.pid = pid
        self.bundleID = bundleID
    }
}

// MARK: - 1. Pasteboard (D9, D10)

/// Plain-text view of the system pasteboard. Deliberately not main-actor bound: the
/// capture code calls it from a detached task with a 200 ms timeout because reading a
/// lazily provided pasteboard can block until the owning app answers.
public protocol Pasteboard: Sendable {
    /// Ownership-change counter. Incremented on every write by any app.
    var changeCount: Int { get }
    /// True when the pasteboard holds no items at all (nothing to restore).
    var isEmpty: Bool { get }
    /// The plain-text item, or nil when the pasteboard holds no text.
    func string() -> String?
    /// Writes plain text. `transient` marks the write so clipboard managers ignore it.
    func setString(_ text: String, transient: Bool)
}

// MARK: - 2. AccessibilityBridge (Capture step 1 to 3)

public enum AccessibilityError: Error, Equatable, Sendable {
    case notTrusted
    case noFocusedElement
    case copyMenuItemNotFound
    case pressFailed
}

@MainActor
public protocol AccessibilityBridge: AnyObject {
    /// AXIsProcessTrusted. Checked on every hotkey press, since a rebuild with a different
    /// signature silently drops the grant.
    var isTrusted: Bool { get }
    /// The frontmost application right now.
    func frontmostApp() -> FrontmostApp?
    /// kAXSelectedTextAttribute of the focused element, nil when absent or empty.
    func focusedSelectedText() throws -> String?
    /// Presses the app's Edit > Copy menu item through the Accessibility API.
    func pressCopyMenuItem(in app: FrontmostApp) throws
    /// Presses the menu item bound to plain Cmd-V in the app, found by its command
    /// character so it works in any UI language (dictation paste, D2 and R2-8).
    func pressPasteMenuItem(in app: FrontmostApp) throws
    /// Posts a synthesized Cmd-V, for apps without a Cmd-V menu item.
    func postPasteKeystroke()
    /// The system-wide focused UI element, nil when the app exposes none (D10).
    func focusedElement() -> FocusedElement?
    /// True while a secure text field (password) has keyboard focus (IsSecureEventInputEnabled).
    var isSecureInputActive: Bool { get }
}

/// Opaque identity of a focused text field. The live bridge wraps an AXUIElement (CF types
/// compare with CFEqual); fakes use any hashable value. Compared before pasting (D10).
public struct FocusedElement: Equatable, @unchecked Sendable {
    private let identity: AnyHashable
    public init(_ identity: AnyHashable) { self.identity = identity }
}

// MARK: - 3. SpeechProvider (Read flow, D11)

/// What to speak and how. Values come from the frozen AppPreset (T9).
public struct SpeechRequest: Sendable, Equatable {
    public var text: String
    public var voiceID: String
    /// Playback multiplier 0.7 ... 2.0. Each provider maps it to its own range.
    public var speed: Double
    /// BCP-47 language override, nil = let the provider detect.
    public var language: String?
    /// Apple voice per BCP-47 language from the frozen preset (ignored by ElevenLabs).
    public var appleVoiceByLanguage: [String: String]
    /// Resume support: speak starting at this character offset of `text`.
    public var startOffset: Int

    public init(text: String, voiceID: String, speed: Double = 1.0, language: String? = nil, appleVoiceByLanguage: [String: String] = [:], startOffset: Int = 0) {
        self.text = text
        self.voiceID = voiceID
        self.speed = speed
        self.language = language
        self.appleVoiceByLanguage = appleVoiceByLanguage
        self.startOffset = startOffset
    }
}

/// Progress events from a playback. Offsets are character offsets into the spoken text.
public enum SpeechEvent: Sendable, Equatable {
    /// First audio is audible.
    case started
    /// The last character that has been played so far.
    case progress(characterOffset: Int)
    /// A status-line note from the provider, e.g. "No German voice installed".
    case notice(String)
    /// Playback reached the end of the text.
    case finished
}

/// Why a playback failed. `lastPlayedOffset` lets the session resume with another provider.
public enum SpeechFailure: Error, Equatable, Sendable {
    /// 401: invalid key or quota exhausted. Stops the read with the Keys action.
    case unauthorized
    /// No first audio chunk within the timeout. Falls to Apple.
    case noFirstChunk
    /// A 200 that carried no audio. Falls to Apple.
    case emptyResponse
    /// The device has no route to the network. Falls to Apple, reason "offline".
    case offline
    /// The stream dropped after audio had started. Falls to Apple from the sentence containing the offset.
    case connectionLost(lastPlayedOffset: Int)
    /// Any other request or decode failure, with a short reason for the status line.
    case other(String)
}

/// One running playback. Created by a provider, owned by the session.
@MainActor
public protocol SpeechPlayback: AnyObject {
    /// Progress and completion. Finishes with `.finished` or throws a `SpeechFailure`.
    var events: AsyncThrowingStream<SpeechEvent, Error> { get }
    /// Stops audio and cancels any network work. Idempotent.
    func cancel()
    /// Holds the audio where it is; network work goes on. `resume()` continues from there.
    func pause()
    func resume()
    /// Adjusts playback speed live while speaking, when supported by the provider.
    func setSpeed(_ speed: Double)
}

public extension SpeechPlayback {
    func setSpeed(_ speed: Double) {}
}

@MainActor
public protocol SpeechProvider: AnyObject {
    /// Starts speaking immediately. Returns once the playback object exists, not when audio starts.
    func speak(_ request: SpeechRequest) -> any SpeechPlayback
}

/// A playback fed text while it is still being written: follow-up answers stream from Claude
/// straight into the voice (docs/designs/smart-read-follow-up.md, latency follow-up).
@MainActor
public protocol StreamingSpeech: SpeechPlayback {
    /// More text to speak, in order. Pieces are joined as they are, without added spaces.
    func append(_ text: String)
    /// No more text is coming: speak what is buffered, then finish.
    func finishText()
}

@MainActor
public protocol StreamingSpeechProvider: AnyObject {
    /// Opens the voice stream. `request.text` and `startOffset` are ignored; text comes through `append`.
    func beginStream(_ request: SpeechRequest) -> any StreamingSpeech
}

// MARK: - 4. AudioPlayer (PCMStreamPlayer, used by the ElevenLabs provider)

@MainActor
public protocol AudioPlayer: AnyObject {
    /// Starts the engine so the first buffer plays without start-up cost.
    func prepare() throws
    /// Schedules 16-bit little-endian mono PCM at 24 kHz. Starts playing on the first call.
    func schedule(pcm16: Data)
    /// Playback rate above 1.0 applied with pitch preserved (the part of speed ElevenLabs cannot do).
    func setRate(_ rate: Double)
    /// Seconds of audio actually rendered since the last `stop()`.
    var playedSeconds: Double { get }
    var isPlaying: Bool { get }
    /// Resolves once every scheduled buffer has been rendered (or after `stop()`).
    /// Throws if audio output failed and could not recover so the session can fall back.
    func waitUntilDone() async throws
    /// Stops immediately and drops every scheduled buffer.
    func stop()
    /// Holds playback; buffers scheduled meanwhile wait. Cleared by `resume()` and `stop()`.
    func pause()
    func resume()
}

// MARK: - Network seam used by the cloud providers

public struct ByteStreamResponse: Sendable {
    public let status: Int
    /// Newline-delimited response body, one element per line.
    public let lines: AsyncThrowingStream<String, Error>
    public init(status: Int, lines: AsyncThrowingStream<String, Error>) {
        self.status = status
        self.lines = lines
    }
}

/// One open WebSocket. Text frames only.
public protocol WebSocketConnection: Sendable {
    func send(_ text: String) async throws
    /// The next message, or nil once the server closed the socket.
    func receive() async throws -> String?
    func close()
}

/// URLSessionWebSocketTask behind a protocol so the streaming voice is tested without a network.
public protocol WebSocketClient: Sendable {
    func connect(_ request: URLRequest) -> any WebSocketConnection
}

/// URLSession.bytes behind a protocol so providers are tested without a network.
public protocol ByteStreamClient: Sendable {
    func stream(_ request: URLRequest) async throws -> ByteStreamResponse
}

public struct HTTPResponse: Sendable {
    public let status: Int
    public let body: Data
    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// URLSession.data behind a protocol, for single-shot JSON APIs (Anthropic Messages).
public protocol HTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponse
    /// Sends `file` as the request body. The live client streams it from disk, so a long
    /// recording never sits in memory (file transcription, eng review R6).
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> HTTPResponse
}

extension HTTPClient {
    /// Default for test clients: the file becomes `httpBody`. The live client overrides this.
    public func upload(_ request: URLRequest, fromFile file: URL) async throws -> HTTPResponse {
        var request = request
        request.httpBody = try Data(contentsOf: file)
        return try await send(request)
    }
}

// MARK: - 5. SessionClock (timeouts and confirm windows)

/// The only time dependency MaagicalCore has, so tests can advance time by hand.
public protocol SessionClock: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct ContinuousSessionClock: SessionClock {
    public init() {}
    public func sleep(for duration: Duration) async throws {
        try await ContinuousClock().sleep(for: duration)
    }
}

// MARK: - 6. SmartReadClient (D5, D12)

public enum SmartReadMode: String, Sendable, Codable, CaseIterable {
    case brief
    case cleanup
}

public struct SmartReadRequest: Sendable, Equatable {
    public var text: String
    public var mode: SmartReadMode
    /// BCP-47 language the answer must be in, nil = same as the source text.
    public var language: String?
    public var model: String
    public var maxTokens: Int
    /// Per-app guidance from the preset (trusted, user-authored), nil = none.
    public var instructions: String?
    /// The AI assistant app the text came from ("Claude"), so the brief relays it by name; nil = not an AI reply.
    public var assistant: String?
    public var aiReply: Bool { assistant != nil }
    /// The listener's prompt edits (Settings > Prompts), empty = the defaults.
    public var prompts: PromptLibrary
    /// The listener's names and terms (Dictation > Vocabulary).
    public var terms: [String]

    public init(text: String, mode: SmartReadMode, language: String? = nil, model: String, maxTokens: Int, instructions: String? = nil, assistant: String? = nil,
                prompts: PromptLibrary = PromptLibrary(), terms: [String] = []) {
        self.terms = terms
        self.text = text
        self.mode = mode
        self.language = language
        self.instructions = instructions
        self.assistant = assistant
        self.prompts = prompts
        self.model = model
        self.maxTokens = maxTokens
    }
}

public enum StopReason: Sendable, Equatable {
    case endTurn
    case maxTokens
    case other(String)
}

public struct SmartReadResponse: Sendable, Equatable {
    public var text: String
    public var stopReason: StopReason
    public init(text: String, stopReason: StopReason) {
        self.text = text
        self.stopReason = stopReason
    }
}

public enum SmartReadFailure: Error, Equatable, Sendable {
    case unauthorized
    case rateLimited
    case overloaded
    case offline
    case timeout
    case other(String)
}

/// One spoken follow-up question and the answer Maagical gave.
public struct ConversationTurn: Sendable, Equatable {
    public var question: String
    public var answer: String
    public init(question: String, answer: String) {
        self.question = question
        self.answer = answer
    }
}

/// A follow-up question about a document that was just read (docs/designs/smart-read-follow-up.md).
public struct AskRequest: Sendable, Equatable {
    public var document: String
    /// The smart read brief, nil when the document was read plainly or not read at all.
    public var brief: String?
    public var turns: [ConversationTurn]
    public var question: String
    /// BCP-47 language the answer must be in, nil = same as the document.
    public var language: String?
    public var model: String
    public var maxTokens: Int
    public var instructions: String?
    /// The listener's prompt edits (Settings > Prompts), empty = the defaults.
    public var prompts: PromptLibrary
    /// The listener's names and terms (Dictation > Vocabulary).
    public var terms: [String]

    public init(document: String, brief: String? = nil, turns: [ConversationTurn] = [], question: String,
                language: String? = nil, model: String, maxTokens: Int, instructions: String? = nil,
                prompts: PromptLibrary = PromptLibrary(), terms: [String] = []) {
        self.prompts = prompts
        self.terms = terms
        self.document = document
        self.brief = brief
        self.turns = turns
        self.question = question
        self.language = language
        self.model = model
        self.maxTokens = maxTokens
        self.instructions = instructions
    }
}

/// One piece of a streamed answer: text as it is written, then why it stopped.
public enum AnswerChunk: Sendable, Equatable {
    case text(String)
    case done(StopReason)
}

public protocol SmartReadClient: Sendable {
    func transform(_ request: SmartReadRequest) async throws -> SmartReadResponse
    /// Streams the answer so speech can start before Claude finishes. Throws SmartReadFailure.
    func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerChunk, Error>
}

// MARK: - 7. SecretsStore (D5 keys in Keychain, cached in memory by the app)

public enum SecretKey: String, Sendable, CaseIterable {
    case elevenLabs = "elevenlabs-api-key"
    case anthropic = "anthropic-api-key"
    /// Groq: dictation transcription and cleanup (VibeFlow 2).
    case groq = "groq-api-key"
    /// Upcoming meetings: the Google refresh token from sign-in.
    case googleRefreshToken = "google-refresh-token"

    /// Read from the Keychain each time it is needed, never cached at launch, so a Keychain
    /// that was locked at launch does not look like "signed out" for the whole session (R12).
    public var readsOnDemand: Bool { self == .googleRefreshToken }
}

public protocol SecretsStore: Sendable {
    func read(_ key: SecretKey) -> String?
    func write(_ value: String, for key: SecretKey) throws
    func delete(_ key: SecretKey) throws
    /// A fresh read that reports Keychain errors instead of treating them as "no value".
    func readOnDemand(_ key: SecretKey) throws -> String?
}

public extension SecretsStore {
    func readOnDemand(_ key: SecretKey) throws -> String? { read(key) }
}

// MARK: - 8. ClipboardSourcing (assistant voice for Shift + smart read)

/// Where the clipboard text came from. macOS does not record who wrote the pasteboard, so the
/// app layer attributes each change to the app that was frontmost while changeCount moved
/// (ClipboardSourceTracker).
@MainActor
public protocol ClipboardSourcing: AnyObject {
    /// Bundle ID of the app that was frontmost when the clipboard last changed, nil when unknown.
    func clipboardSourceBundleID() -> String?
}


// MARK: - Dictation (VibeFlow 2, milestone 1)

public enum MicrophonePermission: Sendable, Equatable {
    case granted
    case denied
    case undetermined
}

public enum RecordingError: Error, Equatable, Sendable {
    case permissionDenied
    case noInputDevice
    case engineFailed(String)
}

/// Microphone capture to 16 kHz mono 16-bit PCM in memory. One recording at a time.
@MainActor
public protocol AudioRecorder: AnyObject {
    var permission: MicrophonePermission { get }
    /// Shows the system prompt when undetermined; returns whether access is granted.
    func requestPermission() async -> Bool
    /// Starts recording from the given input device UID, nil = system default input.
    /// `onReady` runs on the main actor once the first audio arrives, so the start cue only
    /// plays when the microphone is really live (eng review D13).
    func start(deviceUID: String?, onReady: @escaping @MainActor @Sendable () -> Void) throws
    /// Stops and returns everything recorded since start. Empty audio if not recording.
    func stop() -> RecordedAudio
    /// Stops and discards the recording.
    func cancel()
    var isRecording: Bool { get }
}

/// What Whisper returned: the text and the per-segment no-speech probabilities.
public struct Transcription: Sendable, Equatable {
    public var text: String
    public var noSpeechProbabilities: [Double]
    public init(text: String, noSpeechProbabilities: [Double] = []) {
        self.text = text
        self.noSpeechProbabilities = noSpeechProbabilities
    }
}

/// One Whisper segment of a file transcription: times in seconds from the start of the audio
/// that was sent.
public struct WhisperSegment: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    public var noSpeechProbability: Double

    public init(start: Double, end: Double, text: String, noSpeechProbability: Double) {
        self.start = start
        self.end = end
        self.text = text
        self.noSpeechProbability = noSpeechProbability
    }
}

/// One stretch of a file transcript from a whole-file engine (design D3, D5): times in seconds
/// from the start of the file. `speaker` is the engine's id ("speaker_0"), or "channel_0" /
/// "channel_1" in multichannel mode, and nil when the engine cannot tell speakers apart.
public struct SpeakerSegment: Sendable, Equatable {
    public var speaker: String?
    public var start: Double
    public var end: Double
    public var text: String

    public init(speaker: String?, start: Double, end: Double, text: String) {
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct FileTranscriptionOptions: Sendable, Equatable {
    /// nil = let the engine decide (design D3, "Detect automatically").
    public var speakers: Int?
    /// BCP-47 or ISO 639 hint; nil = detect.
    public var language: String?
    /// Label channel 0 and 1 instead of guessing voices (eng review D7).
    public var multichannel: Bool
    /// Names and words to expect, most important first (TranscriptionHints): Scribe key terms,
    /// the Whisper prompt.
    public var terms: [String]

    public init(speakers: Int? = nil, language: String? = nil, multichannel: Bool = false, terms: [String] = []) {
        self.speakers = speakers
        self.language = language
        self.multichannel = multichannel
        self.terms = terms
    }
}

/// An engine that takes a whole file in one go: ElevenLabs Scribe for calls, Apple on-device.
public protocol FileTranscriber: Sendable {
    func transcribe(file: URL, options: FileTranscriptionOptions) async throws -> [SpeakerSegment]
}

/// The memo engine's per-piece call (design D5): Groq Whisper through OpenAITranscriber.
public protocol PieceTranscriber: Sendable {
    /// `prompt` spells names the model should expect (TranscriptionHints.whisperPrompt).
    func transcribeSegments(_ audio: RecordedAudio, language: String?, prompt: String?) async throws -> [WhisperSegment]
}

extension PieceTranscriber {
    public func transcribeSegments(_ audio: RecordedAudio, language: String?) async throws -> [WhisperSegment] {
        try await transcribeSegments(audio, language: language, prompt: nil)
    }
}

extension OpenAITranscriber: PieceTranscriber {}

/// Summary and action items for a finished transcript (design D7). The live implementation
/// asks Claude for structured output; the job validates the result against the transcript.
public protocol TranscriptSummarizer: Sendable {
    func summarize(_ transcript: Transcript) async throws -> Transcript.Summary
}

/// Transcription failures, classified for the fallback table in the design.
public enum TranscriptionFailure: Error, Equatable, Sendable {
    /// 401 or 403. Surfaces with the Keys action; never falls back silently.
    case unauthorized
    /// Any other 4xx (400, 404, 413, ...). Surfaces with the status and message.
    /// `rawBodyBytes` is set when the message is the start of a non-JSON body: shown, never logged.
    case rejected(status: Int, message: String, rawBodyBytes: Int? = nil)
    /// 429.
    case rateLimited
    /// 5xx.
    case serverError(Int)
    /// No route, DNS, connection lost.
    case offline
    /// No response within the transcription deadline.
    case timeout
    /// A 200 the client could not decode.
    case malformed
    /// Apple on-device: the language model is not installed yet.
    case assetsMissing(language: String)
    /// Apple on-device: not available on this macOS version or speech access denied.
    case unavailable(String)
}

public protocol Transcriber: Sendable {
    /// `language` is a BCP-47 hint, nil = let the model detect.
    func transcribe(_ audio: RecordedAudio, language: String?) async throws -> Transcription
}
