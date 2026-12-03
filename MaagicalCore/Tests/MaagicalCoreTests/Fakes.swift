// In-memory implementations of the seven ports. Every MaagicalCore test runs against these;
// none of them touch AppKit, the network, the Keychain or a real clock.

import Foundation
@testable import MaagicalCore

// MARK: - 1. Pasteboard

final class FakePasteboard: Pasteboard, @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    /// True when the pasteboard holds a non-text item (image, file) instead of text.
    private var nonText: Bool
    private(set) var changeCountValue = 0
    private(set) var writes: [(text: String, transient: Bool)] = []
    /// Simulates a lazy provider: reads block this long.
    var readDelay: Duration = .zero
    /// How many reads are slowed by `readDelay` (default: all of them).
    var delayedReads = Int.max
    /// Simulates an owner that does not answer: while set, writes block until the test signals
    /// it, so a deadline always wins regardless of how fast the machine is.
    var writeGate: DispatchSemaphore?

    init(text: String? = nil, nonText: Bool = false) {
        self.text = text
        self.nonText = nonText
    }

    var changeCount: Int { lock.withLock { changeCountValue } }
    var isEmpty: Bool { lock.withLock { text == nil && !nonText } }

    func string() -> String? {
        let shouldDelay: Bool = lock.withLock {
            guard readDelay > .zero, delayedReads > 0 else { return false }
            delayedReads -= 1
            return true
        }
        if shouldDelay { Thread.sleep(forTimeInterval: Double(readDelay.components.seconds) + Double(readDelay.components.attoseconds) / 1e18) }
        return lock.withLock { text }
    }

    func setString(_ text: String, transient: Bool) {
        if let gate = lock.withLock({ writeGate }) { gate.wait() }
        lock.withLock {
            self.text = text
            changeCountValue += 1
            writes.append((text, transient))
        }
    }

    /// Another app writes the pasteboard.
    func externalWrite(_ text: String) {
        lock.withLock {
            self.text = text
            changeCountValue += 1
        }
    }
}

// MARK: - 2. AccessibilityBridge

@MainActor
final class FakeAccessibility: AccessibilityBridge {
    var isTrusted = true
    var frontmost: FrontmostApp? = FrontmostApp(pid: 100, bundleID: "com.apple.Safari")
    var selectedText: String?
    var selectedTextError: AccessibilityError?
    var copyError: AccessibilityError?
    /// What the Copy press puts on the pasteboard, nil = the app does nothing.
    var copyProduces: String?
    /// When set with `clock`, the app writes the pasteboard only after this delay.
    var copyDelay: Duration = .zero
    var clock: FakeClock?
    var pasteboard: FakePasteboard?
    private(set) var copyPresses: [FrontmostApp] = []

    func frontmostApp() -> FrontmostApp? { frontmost }

    // Dictation paste (D2, D10)
    var pasteError: AccessibilityError?
    private(set) var pastePresses: [FrontmostApp] = []
    private(set) var pasteKeystrokes = 0
    var focused: FocusedElement? = FocusedElement("field-1")
    var isSecureInputActive = false

    func pressPasteMenuItem(in app: FrontmostApp) throws {
        if let e = pasteError { throw e }
        pastePresses.append(app)
    }
    func postPasteKeystroke() { pasteKeystrokes += 1 }
    func focusedElement() -> FocusedElement? { focused }

    func focusedSelectedText() throws -> String? {
        if let e = selectedTextError { throw e }
        return selectedText
    }

    func pressCopyMenuItem(in app: FrontmostApp) throws {
        if let e = copyError { throw e }
        copyPresses.append(app)
        guard let produced = copyProduces else { return }
        if copyDelay > .zero, let clock, let pasteboard {
            Task {
                try? await clock.sleep(for: copyDelay)
                pasteboard.externalWrite(produced)
            }
        } else {
            pasteboard?.externalWrite(produced)
        }
    }
}

// MARK: - 3. SpeechProvider

@MainActor
final class FakePlayback: SpeechPlayback {
    let events: AsyncThrowingStream<SpeechEvent, Error>
    private let continuation: AsyncThrowingStream<SpeechEvent, Error>.Continuation
    private(set) var cancelCount = 0
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var speeds: [Double] = []

    init() {
        var c: AsyncThrowingStream<SpeechEvent, Error>.Continuation!
        events = AsyncThrowingStream { c = $0 }
        continuation = c
    }

    func emit(_ event: SpeechEvent) { continuation.yield(event) }
    func fail(_ failure: SpeechFailure) { continuation.finish(throwing: failure) }
    func finish() { continuation.yield(.finished); continuation.finish() }
    func cancel() { cancelCount += 1; continuation.finish() }
    func pause() { pauseCount += 1 }
    func resume() { resumeCount += 1 }
    func setSpeed(_ speed: Double) { speeds.append(speed) }
}

@MainActor
final class FakeSpeechProvider: SpeechProvider {
    private(set) var requests: [SpeechRequest] = []
    private(set) var playbacks: [FakePlayback] = []

    func speak(_ request: SpeechRequest) -> any SpeechPlayback {
        requests.append(request)
        let p = FakePlayback()
        playbacks.append(p)
        return p
    }

    var last: FakePlayback? { playbacks.last }
}

// MARK: - 4. AudioPlayer

@MainActor
final class FakeAudioPlayer: AudioPlayer {
    private(set) var prepared = false
    private(set) var scheduled: [Data] = []
    private(set) var rates: [Double] = []
    private(set) var stopCount = 0
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    var playedSeconds: Double = 0
    private(set) var isPlaying = false
    var prepareError: Error?
    var waitError: Error?

    func prepare() throws {
        if let prepareError { throw prepareError }
        prepared = true
    }
    func schedule(pcm16: Data) { scheduled.append(pcm16); isPlaying = true }
    func setRate(_ rate: Double) { rates.append(rate) }
    func waitUntilDone() async throws {
        isPlaying = false
        if let waitError { throw waitError }
    }
    func stop() { stopCount += 1; isPlaying = false; scheduled.removeAll() }
    func pause() { pauseCount += 1 }
    func resume() { resumeCount += 1 }
}

// MARK: - ByteStreamClient

/// Scripted HTTP line stream. `error` is thrown after `linesBeforeError` lines (nil = never).
final class FakeByteStreamClient: ByteStreamClient, @unchecked Sendable {
    private let lock = NSLock()
    var status = 200
    var lines: [String] = []
    var error: Error?
    var linesBeforeError = Int.max
    /// Thrown from `stream` itself, before any response (e.g. URLError offline).
    var connectError: Error?
    private var _requests: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { _requests } }

    func stream(_ request: URLRequest) async throws -> ByteStreamResponse {
        lock.withLock { _requests.append(request) }
        if let connectError { throw connectError }
        let lines = self.lines, error = self.error, cutoff = self.linesBeforeError
        return ByteStreamResponse(status: status, lines: AsyncThrowingStream { continuation in
            for (i, line) in lines.enumerated() {
                if i >= cutoff, let error { continuation.finish(throwing: error); return }
                continuation.yield(line)
            }
            if let error, lines.count <= cutoff { continuation.finish(throwing: error) } else { continuation.finish() }
        })
    }
}

// MARK: - 5. SessionClock

/// Time only moves when a test calls `advance`. Sleepers whose deadline has passed resume.
final class FakeClock: SessionClock, @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var now: Duration = .zero
    private var sleepers: [Sleeper] = []

    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                let deadline = now + duration
                if deadline <= now {
                    lock.unlock()
                    c.resume()
                } else if Task.isCancelled {
                    // Cancelled between the check above and registration: never park a
                    // continuation nothing will wake.
                    lock.unlock()
                    c.resume(throwing: CancellationError())
                } else {
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: c))
                    lock.unlock()
                }
            }
        } onCancel: {
            let cancelled: Sleeper? = lock.withLock {
                guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: i)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due: [Sleeper] = lock.withLock {
            now += duration
            let ready = sleepers.filter { $0.deadline <= now }.sorted { $0.deadline < $1.deadline }
            sleepers.removeAll { $0.deadline <= now }
            return ready
        }
        for s in due { s.continuation.resume() }
    }
}

// MARK: - HTTPClient

final class FakeHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    var status = 200
    var body = Data()
    var connectError: Error?
    private var _requests: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { _requests } }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        lock.withLock { _requests.append(request) }
        if let connectError { throw connectError }
        return HTTPResponse(status: status, body: body)
    }

    /// Files sent through `upload`, and their size at the time (they are temporary).
    private var _uploads: [(file: URL, bytes: Int)] = []
    var uploads: [(file: URL, bytes: Int)] { lock.withLock { _uploads } }

    func upload(_ request: URLRequest, fromFile file: URL) async throws -> HTTPResponse {
        var request = request
        request.httpBody = try Data(contentsOf: file)
        let bytes = request.httpBody?.count ?? 0
        lock.withLock { _uploads.append((file, bytes)) }
        return try await send(request)
    }
}

// MARK: - 6. SmartReadClient

final class FakeSmartReadClient: SmartReadClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [SmartReadRequest] = []
    var requests: [SmartReadRequest] { lock.withLock { _requests } }
    /// Scripted outcome for the next call.
    var result: Result<SmartReadResponse, SmartReadFailure> = .success(SmartReadResponse(text: "brief", stopReason: .endTurn))
    /// If set, the call suspends until this clock passes the delay (for timeout tests).
    var delay: Duration = .zero
    var clock: FakeClock?
    /// If set, each call parks until `releaseHeld()` and ignores cancellation, like a response
    /// already on the wire: it lands even after the session cancelled the request.
    var holdsResponses = false
    private var held: [CheckedContinuation<Void, Never>] = []
    var heldCount: Int { lock.withLock { held.count } }

    /// Lets the oldest parked call return the scripted `result`.
    func releaseHeld() {
        let next: CheckedContinuation<Void, Never>? = lock.withLock { held.isEmpty ? nil : held.removeFirst() }
        next?.resume()
    }

    func transform(_ request: SmartReadRequest) async throws -> SmartReadResponse {
        lock.withLock { _requests.append(request) }
        if holdsResponses {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.withLock { held.append(c) }
            }
        }
        if delay > .zero, let clock { try await clock.sleep(for: delay) }
        return try result.get()
    }

    private var _asks: [AskRequest] = []
    var asks: [AskRequest] { lock.withLock { _asks } }
    /// Scripted outcome for the next follow-up question, streamed as one text chunk then done.
    var askResult: Result<SmartReadResponse, SmartReadFailure> = .success(SmartReadResponse(text: "answer", stopReason: .endTurn))
    /// When set, streamed instead of `askResult` (to test sentence-by-sentence forwarding).
    var askChunks: [AnswerChunk]?

    func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerChunk, Error> {
        lock.withLock { _asks.append(request) }
        let delay = delay, clock = clock, result = askResult, chunks = askChunks
        return AsyncThrowingStream { continuation in
            Task {
                if delay > .zero, let clock { try? await clock.sleep(for: delay) }
                switch result {
                case .failure(let failure) where chunks == nil:
                    continuation.finish(throwing: failure)
                    return
                case .success(let response) where chunks == nil:
                    continuation.yield(.text(response.text))
                    continuation.yield(.done(response.stopReason))
                default:
                    for chunk in chunks ?? [] { continuation.yield(chunk) }
                }
                continuation.finish()
            }
        }
    }
}

// MARK: - 7. SecretsStore

final class FakeSecrets: SecretsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SecretKey: String]
    var failWrites = false

    init(_ values: [SecretKey: String] = [:]) { self.values = values }

    func read(_ key: SecretKey) -> String? { lock.withLock { values[key] } }
    func write(_ value: String, for key: SecretKey) throws {
        if failWrites { throw NSError(domain: "FakeSecrets", code: 1) }
        lock.withLock { values[key] = value }
    }
    func delete(_ key: SecretKey) throws { lock.withLock { values[key] = nil } }
}

// MARK: - 8. ClipboardSourcing

@MainActor
final class FakeClipboardSource: ClipboardSourcing {
    /// The app the clipboard was copied in, nil = unknown (the default).
    var sourceBundleID: String?
    func clipboardSourceBundleID() -> String? { sourceBundleID }
}


// MARK: - Dictation fakes

@MainActor
final class FakeAudioRecorder: AudioRecorder {
    var permission: MicrophonePermission = .granted
    var grantOnRequest = true
    var startError: RecordingError?
    /// Returned by the next stop().
    var nextAudio = RecordedAudio(pcm16: Data(repeating: 0x40, count: 32_000)) // 1 s
    private(set) var isRecording = false
    private(set) var startedDevices: [String?] = []
    private(set) var permissionRequests = 0
    private(set) var cancelCount = 0

    func requestPermission() async -> Bool {
        permissionRequests += 1
        permission = grantOnRequest ? .granted : .denied
        return grantOnRequest
    }
    /// false: the microphone stays silent until `becomeReady()`, like a slow capture session.
    var readyImmediately = true
    private var onReady: (@MainActor @Sendable () -> Void)?

    func start(deviceUID: String?, onReady: @escaping @MainActor @Sendable () -> Void) throws {
        if let e = startError { throw e }
        startedDevices.append(deviceUID)
        isRecording = true
        if readyImmediately { onReady() } else { self.onReady = onReady }
    }
    func becomeReady() { onReady?(); onReady = nil }
    func stop() -> RecordedAudio {
        guard isRecording else { return .empty }
        isRecording = false
        return nextAudio
    }
    func cancel() { cancelCount += 1; isRecording = false }
}

final class FakeTranscriber: Transcriber, @unchecked Sendable {
    private let lock = NSLock()
    var result: Result<Transcription, TranscriptionFailure> = .success(Transcription(text: "hello world", noSpeechProbabilities: [0.02]))
    var delay: Duration = .zero
    var clock: FakeClock?
    private var _calls: [(RecordedAudio, String?)] = []
    var callCount: Int { lock.withLock { _calls.count } }
    var lastLanguage: String? { lock.withLock { _calls.last?.1 } }

    func transcribe(_ audio: RecordedAudio, language: String?) async throws -> Transcription {
        lock.withLock { _calls.append((audio, language)) }
        if delay > .zero, let clock { try await clock.sleep(for: delay) }
        return try result.get()
    }
}
