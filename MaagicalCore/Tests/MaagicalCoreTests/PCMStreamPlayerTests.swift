import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import MaagicalCore

private final class FakeAudioGraph: AudioPlaybackGraph, @unchecked Sendable {
    private let lock = NSLock()
    let explicitDeviceID: AudioDeviceID?
    var isRunning = false
    var isNodePlaying = false
    var hasValidOutputFormat = true
    var currentDeviceID: AudioDeviceID?
    var playedSeconds: Double = 0
    var startError: Error?
    var failToMarkRunning = false
    private(set) var startCalls = 0
    private(set) var playCalls = 0
    private(set) var pauseCalls = 0
    private(set) var stopNodeCalls = 0
    private(set) var stopEngineCalls = 0
    private(set) var invalidated = false
    private(set) var rates: [Float] = []
    private(set) var playCalledWhileStopped = false
    private var completions: [@Sendable () -> Void] = []
    private var configHandler: (@Sendable () -> Void)?

    var scheduledCount: Int { lock.withLock { completions.count } }

    /// Captures the registered handler so a test can simulate a delayed notification after invalidate().
    var capturedConfigHandler: (@Sendable () -> Void)? { lock.withLock { configHandler } }

    init(explicitDeviceID: AudioDeviceID?, currentDeviceID: AudioDeviceID?) {
        self.explicitDeviceID = explicitDeviceID
        self.currentDeviceID = currentDeviceID
    }

    func setRate(_ rate: Float) { lock.withLock { rates.append(rate) } }

    func prepareAndStart() throws {
        startCalls += 1
        if let startError { throw startError }
        if !failToMarkRunning { isRunning = true }
    }

    func scheduleBuffer(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void) {
        lock.withLock { completions.append(onPlayed) }
    }

    func playNode() {
        playCalls += 1
        if !isRunning { playCalledWhileStopped = true }
        isNodePlaying = true
    }

    func pauseNode() {
        pauseCalls += 1
        isNodePlaying = false
    }

    func stopNode() {
        stopNodeCalls += 1
        isNodePlaying = false
        lock.withLock { completions.removeAll() }
    }

    func stopEngine() {
        stopEngineCalls += 1
        isRunning = false
        isNodePlaying = false
    }

    func observeConfigurationChange(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { configHandler = handler }
    }

    func invalidate() {
        invalidated = true
        isRunning = false
        isNodePlaying = false
        lock.withLock {
            configHandler = nil
            completions.removeAll()
        }
    }

    /// Simulates CoreAudio stopping the engine and posting AVAudioEngineConfigurationChange.
    func triggerConfigurationChange(stopEngine: Bool = true, invalidFormat: Bool = false) {
        if stopEngine {
            isRunning = false
            isNodePlaying = false
        }
        if invalidFormat {
            hasValidOutputFormat = false
        }
        let handler = lock.withLock { configHandler }
        handler?()
    }

    /// Fires all pending `.dataPlayedBack` callbacks and clears them.
    func finishAllBuffers() {
        let callbacks = lock.withLock {
            let c = completions
            completions.removeAll()
            return c
        }
        callbacks.forEach { $0() }
    }

    /// Returns and removes the first scheduled completion so tests can simulate late callbacks.
    func popFirstCompletion() -> (@Sendable () -> Void)? {
        lock.withLock { completions.isEmpty ? nil : completions.removeFirst() }
    }
}

private struct FakeAudioError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class DeviceRouter: @unchecked Sendable {
    var defaultDevice: AudioDeviceID? = 100
    var uidMap: [String: AudioDeviceID] = [:]

    var lookup: AudioOutputLookup {
        AudioOutputLookup(
            deviceIDForUID: { [self] uid in self.uidMap[uid] },
            defaultOutputDevice: { [self] in self.defaultDevice }
        )
    }
}

private final class GraphFactoryBox: @unchecked Sendable {
    private let lock = NSLock()
    private let router: DeviceRouter
    private let configure: (@Sendable (Int, FakeAudioGraph) -> Void)?
    private var _created: [FakeAudioGraph] = []

    var created: [FakeAudioGraph] { lock.withLock { _created } }

    init(router: DeviceRouter = DeviceRouter(), configure: (@Sendable (Int, FakeAudioGraph) -> Void)? = nil) {
        self.router = router
        self.configure = configure
    }

    @MainActor
    func makePlayer() -> PCMStreamPlayer {
        PCMStreamPlayer(prewarm: false, routing: router.lookup) { [self] _, explicit in
            self.build(explicit: explicit)
        }
    }

    private func build(explicit: AudioDeviceID?) -> FakeAudioGraph {
        lock.withLock {
            let index = _created.count
            let g = FakeAudioGraph(explicitDeviceID: explicit, currentDeviceID: explicit ?? router.defaultDevice)
            configure?(index, g)
            _created.append(g)
            return g
        }
    }
}

@Suite("PCMStreamPlayer: recovery and output routing") @MainActor
struct PCMStreamPlayerTests {
    private let pcmChunk = Data(repeating: 0x01, count: 480) // 240 Int16 frames

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func rebuildsGraphWhenStartThrowsAudioFormatError() throws {
        let box = GraphFactoryBox()
        let player = box.makePlayer()

        // First read starts cleanly on graph 0, then idle-stops.
        try player.prepare()
        #expect(box.created.count == 1)
        box.created[0].stopEngine()

        // CoreAudio later poisons graph 0 so start() throws -10875.
        box.created[0].startError = NSError(domain: "com.apple.coreaudio.avfaudio", code: -10875)

        // Next prepare() must catch the failure, invalidate graph 0, build graph 1, and start cleanly.
        try player.prepare()
        #expect(box.created.count == 2)
        #expect(box.created[0].invalidated)
        #expect(box.created[1].isRunning)
    }

    @Test func rebuildsGraphWhenOutputFormatOrDeviceIsInvalid() throws {
        let box = GraphFactoryBox()
        let player = box.makePlayer()

        try player.prepare()
        #expect(box.created.count == 1)
        box.created[0].stopEngine()

        // Device ID becomes 0 (nil) and output format becomes invalid while idle.
        box.created[0].currentDeviceID = nil
        box.created[0].hasValidOutputFormat = false

        try player.prepare()
        #expect(box.created.count == 2)
        #expect(box.created[0].invalidated)
        #expect(box.created[0].startCalls == 1, "does not even retry the invalid graph")
        #expect(box.created[1].isRunning)
    }

    @Test func rebuildsWhenSystemDefaultOutputDeviceChangesWhileIdle() throws {
        let router = DeviceRouter()
        router.defaultDevice = 100
        let box = GraphFactoryBox(router: router)
        let player = box.makePlayer()

        try player.prepare()
        box.created[0].stopEngine()

        // System default changes from Speakers (100) to AirPods (200) without a notification arriving first.
        router.defaultDevice = 200
        try player.prepare()
        #expect(box.created.count == 2)
        #expect(box.created[0].invalidated)
        #expect(box.created[1].explicitDeviceID == nil, "keeps following system output without pinning")
        #expect(box.created[1].currentDeviceID == 200)
        #expect(box.created[1].isRunning)
    }

    @Test func configurationChangeWhileIdleTearsDownGraphForNextRead() async throws {
        let box = GraphFactoryBox()
        let player = box.makePlayer()

        try player.prepare()
        box.created[0].stopEngine()
        box.created[0].triggerConfigurationChange(stopEngine: true)
        await settle()

        #expect(box.created[0].invalidated)
        #expect(box.created.count == 1, "does not eagerly build while idle")

        try player.prepare()
        #expect(box.created.count == 2)
        #expect(box.created[1].isRunning)
    }

    @Test func benignConfigurationChangeWhileRunningHealthyLeavesGraphAlone() async throws {
        let box = GraphFactoryBox()
        let player = box.makePlayer()

        try player.prepare()
        // Explicit-device setup can post a config-change notification after start while still running cleanly.
        box.created[0].triggerConfigurationChange(stopEngine: false, invalidFormat: false)
        await settle()

        #expect(!box.created[0].invalidated)
        #expect(box.created[0].isRunning)
        #expect(box.created.count == 1)
    }

    @Test func staleConfigurationChangeFromReplacedGraphIsIgnored() async throws {
        let box = GraphFactoryBox()
        let player = box.makePlayer()

        try player.prepare()
        let oldHandler = try #require(box.created[0].capturedConfigHandler)
        box.created[0].stopEngine()
        box.created[0].triggerConfigurationChange(stopEngine: true)
        await settle()

        try player.prepare()
        #expect(box.created.count == 2)
        #expect(box.created[1].isRunning)

        // Even if a delayed notification from graph 0 runs after graph 1 is live, graph 1 stays untouched.
        oldHandler()
        await settle()
        #expect(!box.created[1].invalidated)
        #expect(box.created[1].isRunning)
    }

    @Test func configurationChangeMidPlaybackRebuildsAndReschedulesPendingBuffers() async throws {
        let router = DeviceRouter()
        let box = GraphFactoryBox(router: router)
        let player = box.makePlayer()

        // 4800 frames at 24 kHz = 0.2 s per chunk.
        let chunk = Data(repeating: 0x01, count: 4800 * 2)
        try player.prepare()
        player.setRate(1.25)
        player.schedule(pcm16: chunk)
        player.schedule(pcm16: chunk)
        #expect(box.created[0].scheduledCount == 2)

        // Chunk 0 completes (0.2 s heard); chunk 1 is halfway through (0.35 s rendered) when route changes.
        box.created[0].popFirstCompletion()?()
        await settle()
        let lateCallback = box.created[0].popFirstCompletion()
        box.created[0].playedSeconds = 0.35

        let done = Task { try await player.waitUntilDone() }
        await settle()

        // Audio route changes mid-read (e.g., AirPods put on).
        router.defaultDevice = 200
        box.created[0].triggerConfigurationChange(stopEngine: true)
        await settle()

        #expect(box.created.count == 2)
        #expect(box.created[0].invalidated)
        #expect(box.created[1].isRunning)
        #expect(box.created[1].isNodePlaying)
        #expect(box.created[1].rates.last == 1.25, "playback rate carries over to the rebuilt graph")
        #expect(box.created[1].scheduledCount == 1, "only the unplayed buffer is rescheduled on the fresh graph")
        #expect(abs(player.playedSeconds - 0.2) < 0.0001, "offset matches the start of the requeued buffer, not past it")

        // Late callback from graph 0 must not prematurely finish graph 1's playback.
        lateCallback?()
        await settle()
        #expect(player.isPlaying)

        // Finishing the rescheduled buffer on graph 1 resolves waitUntilDone() and resets playedSecondsOffset.
        box.created[1].finishAllBuffers()
        try await done.value
        #expect(!player.isPlaying)
        #expect(player.playedSeconds == 0)
    }

    @Test func configurationChangeBetweenChunksPreservesCompletedPlaybackOffset() async throws {
        let router = DeviceRouter()
        let box = GraphFactoryBox(router: router)
        let player = box.makePlayer()

        let chunk = Data(repeating: 0x01, count: 4800 * 2) // 0.2 s at 24 kHz
        try player.prepare()
        player.schedule(pcm16: chunk)
        box.created[0].finishAllBuffers()
        await settle()

        // Queue is temporarily empty between chunk 0 and chunk 1 when the output route changes.
        router.defaultDevice = 200
        box.created[0].triggerConfigurationChange(stopEngine: true)
        await settle()
        #expect(box.created[0].invalidated)
        #expect(abs(player.playedSeconds - 0.2) < 0.0001)

        // Chunk 1 arrives on the rebuilt graph; playedSeconds continues from 0.2 s instead of resetting to 0.
        player.schedule(pcm16: chunk)
        #expect(box.created.count == 2)
        box.created[1].playedSeconds = 0.05
        #expect(abs(player.playedSeconds - 0.25) < 0.0001)

        let done = Task { try await player.waitUntilDone() }
        await settle()
        box.created[1].finishAllBuffers()
        try await done.value
        #expect(abs(player.playedSeconds - 0.05) < 0.0001, "offset resets to 0 when the read finishes")

        // A route change before any audio on the next read must not carry over prior completedSeconds.
        try player.prepare()
        router.defaultDevice = 300
        box.created[1].triggerConfigurationChange(stopEngine: true)
        await settle()
        #expect(player.playedSeconds == 0)
    }

    @Test func configurationChangeWhilePausedResumesCleanlyOnFreshGraph() async throws {
        let router = DeviceRouter()
        let box = GraphFactoryBox(router: router)
        let player = box.makePlayer()

        try player.prepare()
        player.schedule(pcm16: pcmChunk)
        player.pause()
        #expect(!box.created[0].isNodePlaying)

        // Device changes during the pause; graph is torn down and no new graph is built yet.
        router.defaultDevice = 200
        box.created[0].triggerConfigurationChange(stopEngine: true)
        await settle()
        #expect(box.created[0].invalidated)
        #expect(box.created.count == 1)

        // Another chunk arrives from ElevenLabs while paused.
        player.schedule(pcm16: pcmChunk)
        #expect(box.created.count == 1, "does not start the engine while paused")

        let done = Task { try await player.waitUntilDone() }
        await settle()

        // Resuming builds a fresh graph on the new device and plays both queued chunks.
        player.resume()
        #expect(box.created.count == 2)
        #expect(box.created[1].isRunning)
        #expect(box.created[1].isNodePlaying)
        #expect(box.created[1].scheduledCount == 2)

        box.created[1].finishAllBuffers()
        try await done.value
    }

    @Test func failedMidPlaybackRecoverySurfacesErrorFromWaitUntilDone() async throws {
        let box = GraphFactoryBox { index, g in
            if index >= 1 {
                g.startError = FakeAudioError(message: "no output device")
            }
        }
        let player = box.makePlayer()

        try player.prepare()
        player.schedule(pcm16: pcmChunk)
        let done = Task { try await player.waitUntilDone() }
        await settle()

        box.created[0].triggerConfigurationChange(stopEngine: true)
        await settle()

        // waitUntilDone() must throw instead of resolving as Done so ReadSession falls back.
        await #expect(throws: Error.self) { try await done.value }
        #expect(!player.isPlaying)
    }

    @Test func scheduleWhenEngineCannotStartNeverPlaysStoppedNodeAndSurfacesError() async {
        let box = GraphFactoryBox { _, g in
            g.startError = FakeAudioError(message: "no device")
        }
        let player = box.makePlayer()

        player.schedule(pcm16: pcmChunk)
        #expect(box.created.allSatisfy { !$0.playCalledWhileStopped })
        await #expect(throws: Error.self) { try await player.waitUntilDone() }
    }

    @Test func customSpeakerRejectingBindingOrStartFallsBackToSystemOutput() throws {
        let router = DeviceRouter()
        router.defaultDevice = 100
        router.uidMap = ["flaky-hdmi": 300]
        let box = GraphFactoryBox(router: router) { _, g in
            if g.explicitDeviceID == 300 {
                // Simulates AUHAL rejecting the binding so currentDeviceID stays on system output (100).
                g.currentDeviceID = 100
            }
        }
        let player = box.makePlayer()
        player.outputDeviceUID = "flaky-hdmi"

        try player.prepare()
        #expect(box.created.count == 2)
        #expect(box.created[0].invalidated)
        #expect(box.created[1].explicitDeviceID == nil, "fell back to a clean system-output graph")
        #expect(box.created[1].isRunning)
    }

    @Test func customSpeakerStartFailureFallsBackToSystemOutput() throws {
        let router = DeviceRouter()
        router.defaultDevice = 100
        router.uidMap = ["dying-speaker": 300]
        let box = GraphFactoryBox(router: router) { _, g in
            if g.explicitDeviceID == 300 {
                g.startError = FakeAudioError(message: "device disconnected")
            }
        }
        let player = box.makePlayer()
        player.outputDeviceUID = "dying-speaker"

        try player.prepare()
        #expect(box.created.count == 2)
        #expect(box.created[0].invalidated)
        #expect(box.created[1].explicitDeviceID == nil)
        #expect(box.created[1].isRunning)
    }

    @Test func unpluggedCustomSpeakerFallsBackToSystemOutputAndRebindsWhenReturned() throws {
        let router = DeviceRouter()
        router.defaultDevice = 100
        router.uidMap = ["monitor-hdmi": 300]
        let box = GraphFactoryBox(router: router)
        let player = box.makePlayer()

        // Custom speaker present: graph is explicitly pinned to device 300.
        player.outputDeviceUID = "monitor-hdmi"
        try player.prepare()
        #expect(box.created.count == 1)
        #expect(box.created[0].explicitDeviceID == 300)
        box.created[0].stopEngine()

        // Monitor is unplugged: falls back to system output (100) cleanly.
        router.uidMap.removeAll()
        try player.prepare()
        #expect(box.created.count == 2)
        #expect(box.created[0].invalidated)
        #expect(box.created[1].explicitDeviceID == nil)
        #expect(box.created[1].currentDeviceID == 100)
        box.created[1].stopEngine()

        // Monitor is plugged back in: rebinds explicitly to device 305.
        router.uidMap["monitor-hdmi"] = 305
        try player.prepare()
        #expect(box.created.count == 3)
        #expect(box.created[1].invalidated)
        #expect(box.created[2].explicitDeviceID == 305)
        box.created[2].stopEngine()

        // Switching back to System output tears down the pinned graph.
        player.outputDeviceUID = nil
        #expect(box.created[2].invalidated)
        try player.prepare()
        #expect(box.created.count == 4)
        #expect(box.created[3].explicitDeviceID == nil)
        #expect(box.created[3].currentDeviceID == 100)
    }

    @Test func livePlayerPreparesSetsRateAndStopsCleanly() throws {
        guard PCMStreamPlayer.defaultOutputDevice() != nil else { return }
        let player = PCMStreamPlayer()
        try player.prepare()
        player.setRate(1.2)
        player.stop()
        #expect(!player.isPlaying)
    }
}
